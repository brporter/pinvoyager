use super::*;
use axum::{
    Router,
    body::Bytes,
    extract::State,
    http::{HeaderMap, StatusCode, Uri},
};
use figment::providers::Format as _;
use tokio::{net::TcpListener, sync::mpsc};
use tower::ServiceExt as _;

#[test]
fn absent_and_invalid_endpoints_do_not_start_a_provider() {
    let mut config = TelemetryConfig::default();
    assert!(
        build_provider(&config)
            .expect("unset is supported")
            .is_none()
    );
    for endpoint in [
        "not a URL",
        "ftp://collector/v1/metrics",
        "http://collector/v1/traces",
        "http://collector/v1/metrics?value=test",
        "http://collector/v1/metrics#fragment",
        "http://user@collector/v1/metrics",
    ] {
        config.metrics_otlp_endpoint = Some(endpoint.to_owned());
        assert!(build_provider(&config).is_err(), "{endpoint}");
    }
}

#[sqlx::test]
async fn metrics_use_the_exact_binary_http_path(pool: PgPool) {
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("listen");
    let address = listener.local_addr().expect("address");
    let (sender, mut receiver) = mpsc::unbounded_channel();
    let receiver_app = Router::new()
        .fallback(
            |State(sender): State<mpsc::UnboundedSender<(Uri, HeaderMap, Bytes)>>,
             uri: Uri,
             headers: HeaderMap,
             body: Bytes| async move {
                sender.send((uri, headers, body)).expect("record export");
                StatusCode::OK
            },
        )
        .with_state(sender);
    let service =
        tokio::spawn(async move { axum::serve(listener, receiver_app).await.expect("server") });
    let provider = init_metrics(&TelemetryConfig {
        metrics_otlp_endpoint: Some(format!("http://{address}/v1/metrics")),
        ..Default::default()
    })
    .expect("configured")
    .expect("provider");
    let metrics = instruments().expect("metrics installed");
    for status in [200, 304, 400, 507, 100] {
        metrics.response("photo_upload", status, Duration::from_millis(2));
    }
    metrics.cleanup(&[("removed", 3)]);
    metrics.pending.record(12, &[]);
    let scratch = crate::photos::decode::testutil::ScratchDir::new("metrics-storage");
    let mut config = crate::Config::from_figment(figment::Figment::from(
        figment::providers::Toml::string(include_str!("../../../../config.toml")),
    ))
    .expect("worker configuration");
    config.photos.storage_root = scratch.path().to_path_buf();
    let config = std::sync::Arc::new(config);
    let user = crate::db::repo::users::create(&pool, None, None)
        .await
        .expect("owner");
    let voyage = crate::photo_voyage::fixture_voyage(&pool, user.id).await;
    let hash = crate::photos::storage::ContentHash::try_from("ea".repeat(32)).expect("hash");
    let path = crate::photos::storage::original_path(scratch.path(), &hash);
    std::fs::create_dir_all(path.parent().expect("directories")).expect("directory");
    image::RgbImage::new(2, 2)
        .save_with_format(&path, image::ImageFormat::Jpeg)
        .expect("image");
    let id: uuid::Uuid = sqlx::query_scalar("INSERT INTO photos(id,owner_id,voyage_id,content_hash,byte_size,width,height,original_format) VALUES(gen_random_uuid(),$1,$2,$3,8,2,2,'jpeg') RETURNING id")
        .bind(user.id).bind(voyage).bind(hash.as_str()).fetch_one(&pool).await.expect("photo");
    let queue = crate::photos::worker::spawn(pool.clone(), config.clone());
    let state = crate::AppState::new(
        pool.clone(),
        config,
        crate::auth::ProviderRegistry::empty(),
        queue.clone(),
    );
    let response = crate::http::router(state)
        .oneshot(
            axum::http::Request::get("/health")
                .body(axum::body::Body::empty())
                .expect("request"),
        )
        .await
        .expect("response");
    assert_eq!(response.status(), StatusCode::OK);
    drop(checkout(&pool).await.expect("checkout"));
    crate::photos::cleanup::sweep(&pool, scratch.path())
        .await
        .expect("cleanup pass");
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let status: String =
                sqlx::query_scalar("SELECT variant_status FROM photos WHERE id=$1")
                    .bind(id)
                    .fetch_one(&pool)
                    .await
                    .expect("status");
            if status == "ready" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("conversion");
    queue.shutdown(Duration::from_secs(2)).await;
    let provider = tokio::task::spawn_blocking(move || {
        provider.force_flush().expect("flush");
        provider
    })
    .await
    .expect("flush task");
    let (uri, headers, body) = receiver.recv().await.expect("metric export");
    assert_eq!(uri.path(), "/v1/metrics");
    assert_eq!(headers["content-type"], "application/x-protobuf");
    let payload = String::from_utf8_lossy(&body);
    for name in [
        "pinvoyager.http.requests",
        "pinvoyager.photos.cleanup",
        "photo_upload",
        "pinvoyager.photos.pending",
        "pinvoyager.photos.decode",
        "pinvoyager.db.checkout",
    ] {
        assert!(payload.contains(name), "{name}");
    }
    assert!(!payload.contains(hash.as_str()));
    shutdown_metrics(Some(provider)).await;
    shutdown_metrics(None).await;
    service.abort();
}

#[tokio::test]
async fn metrics_shutdown_tolerates_a_provider_that_already_stopped() {
    let provider = SdkMeterProvider::default();
    provider.shutdown().expect("initial shutdown");
    shutdown_metrics(Some(provider)).await;
}
