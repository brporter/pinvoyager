//! Request-scoped middleware: request id generation and propagation, tracing
//! spans, and timeouts.
//!
//! The request id must reach the client (header at minimum) and appear on
//! every log line for that request. That pairing is what makes the design's
//! "Reference 7f3a-2b91" error screen actually useful — the user quotes it and
//! it finds the log.

use std::{net::SocketAddr, time::Duration};

use axum::Router;
use axum::body::Body;
use axum::http::{HeaderValue, Method, Request, StatusCode};
use axum::{
    extract::{ConnectInfo, MatchedPath, State},
    middleware::{Next, from_fn_with_state},
    response::{IntoResponse, Response},
};
use tower::ServiceBuilder;
use tower_http::limit::RequestBodyLimitLayer;
use tower_http::request_id::{
    MakeRequestId, PropagateRequestIdLayer, RequestId, SetRequestIdLayer,
};
use tower_http::trace::OnResponse;
use tower_http::trace::{DefaultOnFailure, DefaultOnResponse, TraceLayer};
use tracing::Level;
use tracing_opentelemetry::OpenTelemetrySpanExt;
use uuid::Uuid;

use crate::config::ServerConfig;

/// Global request body limit: 32 MiB, including multipart framing. Uploads
/// also enforce their configured request limit; buffered JSON extractors use
/// axum's smaller default limit.
const MAX_REQUEST_BODY_BYTES: usize = 32 * 1024 * 1024;
const SLOW_LIVENESS: Duration = Duration::from_secs(1);

#[derive(Clone, Copy)]
struct LocalLiveness;

#[derive(Clone, Copy)]
struct RequestOperation(&'static str);

/// Applies the middleware stack. Order matters: request id is outermost so
/// that even a rejection from an inner layer carries one.
///
/// Takes the server config because two of the layers are configured from it.
/// [`crate::http::router`] is the only caller, and it has the state to hand.
pub fn apply(router: Router, config: &ServerConfig) -> Router {
    // ServiceBuilder lists layers from outermost to innermost: set request ID,
    // propagate it to the response, trace, time out, then limit the body.
    // Client-supplied request IDs are preserved; they are not trusted identifiers.
    let stack = ServiceBuilder::new()
        .layer(SetRequestIdLayer::x_request_id(MakeRequestUuidV7))
        .layer(PropagateRequestIdLayer::x_request_id())
        .layer(
            TraceLayer::new_for_http()
                .make_span_with(make_request_span)
                // INFO, not the DEBUG default: this is the access log, and it
                // is the line that carries the request id, latency and status.
                .on_response(
                    |response: &axum::http::Response<Body>,
                     latency: Duration,
                     span: &tracing::Span| {
                        if log_response(response, latency) {
                            DefaultOnResponse::new()
                                .level(Level::INFO)
                                .on_response(response, latency, span);
                        }
                        if let Some(metrics) = crate::telemetry::instruments()
                            && let Some(operation) = response.extensions().get::<RequestOperation>()
                        {
                            metrics.response(operation.0, response.status().as_u16(), latency);
                        }
                        span.record("http.response.status_code", response.status().as_u16());
                        if response.status().is_server_error() {
                            span.record("otel.status_code", "ERROR");
                        }
                    },
                )
                .on_failure(DefaultOnFailure::new().level(Level::ERROR)),
        )
        .map_response(|mut response: axum::http::Response<_>| {
            crate::telemetry::inject_context(
                &tracing::Span::current().context(),
                response.headers_mut(),
            );
            response
        })
        .layer(from_fn_with_state(
            Deadlines {
                request: Duration::from_secs(config.request_timeout_secs),
                upload: Duration::from_secs(config.upload_request_timeout_secs),
                upload_idle: Duration::from_secs(config.upload_body_idle_timeout_secs),
            },
            timeout_request,
        ))
        .layer(RequestBodyLimitLayer::new(MAX_REQUEST_BODY_BYTES))
        // `RequestBodyLimit` hands its inner service a `Limited<Body>`, but
        // axum's router only speaks `axum::body::Body`. Mapping it back is
        // what makes the two compose; the limit is still enforced, because
        // `Body::new` re-wraps the limited body rather than unwrapping it, so
        // an oversized chunked body still fails mid-stream — not only the
        // ones that declare an honest `Content-Length`.
        .map_request(|req: Request<_>| req.map(Body::new));

    router.layer(stack)
}

#[derive(Clone, Copy)]
struct Deadlines {
    request: Duration,
    upload: Duration,
    upload_idle: Duration,
}

async fn timeout_request(
    State(deadlines): State<Deadlines>,
    request: Request<Body>,
    next: Next,
) -> Response {
    let local_liveness = is_local_liveness(&request);
    let upload = request.method() == axum::http::Method::POST
        && request
            .extensions()
            .get::<MatchedPath>()
            .is_some_and(|path| path.as_str() == "/api/voyages/{id}/photos");
    let operation = request_operation(request.method(), upload);
    let request = if upload {
        request.map(|body| {
            Body::new(tower_http::timeout::TimeoutBody::new(
                deadlines.upload_idle,
                body,
            ))
        })
    } else {
        request
    };
    let mut response = match tokio::time::timeout(
        if upload {
            deadlines.upload
        } else {
            deadlines.request
        },
        next.run(request),
    )
    .await
    {
        Ok(response) => response,
        Err(_) => StatusCode::REQUEST_TIMEOUT.into_response(),
    };
    if local_liveness {
        response.extensions_mut().insert(LocalLiveness);
    } else {
        response.extensions_mut().insert(operation);
    }
    response
}

fn request_operation(method: &Method, upload: bool) -> RequestOperation {
    RequestOperation(if upload {
        "photo_upload"
    } else if matches!(*method, Method::GET | Method::HEAD) {
        "read"
    } else {
        "write"
    })
}

fn is_local_liveness(request: &Request<Body>) -> bool {
    request.method() == Method::GET
        && request
            .uri()
            .path_and_query()
            .is_some_and(|path| path == "/health")
        && request
            .extensions()
            .get::<ConnectInfo<SocketAddr>>()
            .is_some_and(|ConnectInfo(peer)| peer.ip().is_loopback())
}

fn log_response(response: &axum::http::Response<Body>, latency: Duration) -> bool {
    response.status() != StatusCode::OK
        || latency >= SLOW_LIVENESS
        || response.extensions().get::<LocalLiveness>().is_none()
}

/// Builds the per-request span.
///
/// The span is deliberately `INFO`. A `DEBUG` span would be filtered out under
/// the default `info` directive, and a span that is not recorded contributes
/// no fields — the request id would silently vanish from every log line, which
/// is the one thing this middleware exists to guarantee.
fn make_request_span(request: &Request<Body>) -> tracing::Span {
    let request_id = request
        .extensions()
        .get::<RequestId>()
        .and_then(|id| id.header_value().to_str().ok())
        .unwrap_or("unknown");

    // Fields are flat and low-cardinality-first so JSON output stays greppable.
    // Exclude query strings: authentication callbacks carry OAuth `code` and
    // `state` values that must not appear in logs.
    let route = request
        .extensions()
        .get::<axum::extract::MatchedPath>()
        .map_or("unknown", |path| path.as_str());
    let span = tracing::info_span!(parent: None,
        "http_request",
        otel.name = %format!("{} {}", request.method(), route),
        otel.kind = "server",
        otel.status_code = tracing::field::Empty,
        http.request.method = %request.method(),
        http.route = %route,
        http.response.status_code = tracing::field::Empty,
        request_id = %request_id,
        method = %request.method(),
        path = %request.uri().path(),
        version = ?request.version(),
    );
    let _ = span.set_parent(crate::telemetry::extract_context(request.headers()));
    span
}

/// A [`MakeRequestId`] producing UUIDv7s.
///
/// v7 rather than tower-http's built-in v4 `MakeRequestUuid`: the first 48 bits
/// are a millisecond timestamp, so ids sort chronologically. When a user quotes
/// a reference from an error screen, an ordered id narrows the log search to a
/// point in time by itself.
#[derive(Clone, Copy, Default)]
struct MakeRequestUuidV7;

impl MakeRequestId for MakeRequestUuidV7 {
    fn make_request_id<B>(&mut self, _request: &Request<B>) -> Option<RequestId> {
        // A hyphenated UUID is always visible ASCII, so the parse cannot fail;
        // `Option` exists for generators that can, and returning `None` here
        // would simply mean "no id", which is not worth a panic.
        HeaderValue::from_str(&Uuid::now_v7().to_string())
            .ok()
            .map(RequestId::new)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_quick_successful_loopback_liveness_is_quiet() {
        for (method, path, peer, probe) in [
            (Method::GET, "/health", Some("127.0.0.1:1234"), true),
            (Method::GET, "/health", Some("[::1]:1234"), true),
            (Method::GET, "/health", Some("192.0.2.5:1234"), false),
            (Method::GET, "/health", None, false),
            (Method::GET, "/health?x=1", Some("127.0.0.1:1234"), false),
            (Method::GET, "/healthcheck", Some("127.0.0.1:1234"), false),
            (Method::GET, "/auth/callback", Some("127.0.0.1:1234"), false),
            (Method::HEAD, "/health", Some("127.0.0.1:1234"), false),
        ] {
            let mut request = Request::builder()
                .method(method)
                .uri(path)
                .header("x-forwarded-for", "127.0.0.1")
                .body(Body::empty())
                .expect("request fixture");
            if let Some(peer) = peer {
                request.extensions_mut().insert(ConnectInfo(
                    peer.parse::<SocketAddr>().expect("peer fixture"),
                ));
            }
            assert_eq!(is_local_liveness(&request), probe);
        }
        let mut response = axum::http::Response::new(Body::empty());
        assert!(log_response(&response, Duration::ZERO));
        response.extensions_mut().insert(LocalLiveness);
        assert!(!log_response(&response, Duration::ZERO));
        assert!(log_response(&response, SLOW_LIVENESS));
        *response.status_mut() = StatusCode::INTERNAL_SERVER_ERROR;
        assert!(log_response(&response, Duration::ZERO));
    }

    #[tokio::test]
    async fn only_a_direct_loopback_health_response_receives_the_quiet_marker() {
        use tower::ServiceExt as _;
        let deadlines = Deadlines {
            request: Duration::from_secs(1),
            upload: Duration::from_secs(1),
            upload_idle: Duration::from_secs(1),
        };
        let router = axum::Router::new()
            .route("/health", axum::routing::get(|| async { StatusCode::OK }))
            .layer(axum::middleware::from_fn_with_state(
                deadlines,
                timeout_request,
            ));
        for (peer, quiet) in [("127.0.0.1:1234", true), ("192.0.2.5:1234", false)] {
            let request = Request::builder()
                .uri("/health")
                .extension(ConnectInfo(peer.parse::<SocketAddr>().expect("address")))
                .body(Body::empty())
                .expect("request");
            let reply = router.clone().oneshot(request).await.expect("reply");
            assert_eq!(reply.extensions().get::<LocalLiveness>().is_some(), quiet);
        }
    }
}
