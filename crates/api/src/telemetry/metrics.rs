//! Low-cardinality measurements for an optional, private metrics receiver.

use std::{
    sync::OnceLock,
    time::{Duration, Instant},
};

use opentelemetry::{
    KeyValue,
    metrics::{Counter, Gauge, Histogram, MeterProvider as _},
};
use opentelemetry_otlp::{MetricExporter, Protocol, WithExportConfig};
use opentelemetry_sdk::{
    Resource,
    metrics::{PeriodicReader, SdkMeterProvider},
};
use sqlx::{PgPool, Postgres, pool::PoolConnection};
use url::Url;

use super::TelemetryError;
use crate::config::TelemetryConfig;

const HISTOGRAM_BOUNDS: &[f64] = &[0.005, 0.025, 0.1, 0.25, 1., 5.];
static METRICS: OnceLock<Instruments> = OnceLock::new();

pub(crate) struct Instruments {
    requests: Counter<u64>,
    request_duration: Histogram<f64>,
    pub(crate) pending: Gauge<u64>,
    pub(crate) oldest_pending: Gauge<f64>,
    pub(crate) decode_duration: Histogram<f64>,
    pub(crate) pool_wait: Histogram<f64>,
    cleanup: Counter<u64>,
}

impl Instruments {
    fn new(provider: &SdkMeterProvider) -> Self {
        let meter = provider.meter("pinvoyager");
        let duration = |name| {
            meter
                .f64_histogram(name)
                .with_unit("s")
                .with_boundaries(HISTOGRAM_BOUNDS.to_vec())
                .build()
        };
        Self {
            requests: meter.u64_counter("pinvoyager.http.requests").build(),
            request_duration: duration("pinvoyager.http.duration"),
            pending: meter.u64_gauge("pinvoyager.photos.pending").build(),
            oldest_pending: meter
                .f64_gauge("pinvoyager.photos.oldest_pending")
                .with_unit("s")
                .build(),
            decode_duration: duration("pinvoyager.photos.decode"),
            pool_wait: duration("pinvoyager.db.checkout"),
            cleanup: meter.u64_counter("pinvoyager.photos.cleanup").build(),
        }
    }

    pub(crate) fn response(&self, operation: &'static str, status: u16, duration: Duration) {
        let class = match status {
            200..=299 => "2xx",
            300..=399 => "3xx",
            400..=499 => "4xx",
            500..=599 => "5xx",
            _ => "other",
        };
        let operation = KeyValue::new("operation", operation);
        self.requests
            .add(1, &[operation.clone(), KeyValue::new("class", class)]);
        self.request_duration
            .record(duration.as_secs_f64(), &[operation]);
    }

    pub(crate) fn cleanup(&self, counts: &[(&'static str, usize)]) {
        for (event, count) in counts {
            self.cleanup
                .add(*count as u64, &[KeyValue::new("event", *event)]);
        }
    }
}

pub(crate) fn instruments() -> Option<&'static Instruments> {
    METRICS.get()
}

pub(crate) async fn checkout(pool: &PgPool) -> Result<PoolConnection<Postgres>, sqlx::Error> {
    let start = Instant::now();
    let connection = pool.acquire().await;
    if let Some(metrics) = instruments() {
        metrics.pool_wait.record(start.elapsed().as_secs_f64(), &[]);
    }
    connection
}

/// Starts only metric export. The trace endpoint and protocol are independent.
pub fn init_metrics(config: &TelemetryConfig) -> Result<Option<SdkMeterProvider>, TelemetryError> {
    let Some(provider) = build_provider(config)? else {
        return Ok(None);
    };
    let _ = METRICS.set(Instruments::new(&provider));
    Ok(Some(provider))
}

fn build_provider(config: &TelemetryConfig) -> Result<Option<SdkMeterProvider>, TelemetryError> {
    let Some(endpoint) = config
        .metrics_otlp_endpoint
        .as_deref()
        .filter(|value| !value.is_empty())
    else {
        return Ok(None);
    };
    let url = Url::parse(endpoint).map_err(|error| TelemetryError(Box::new(error)))?;
    if !matches!(url.scheme(), "http" | "https")
        || url.path() != "/v1/metrics"
        || url.query().is_some()
        || url.fragment().is_some()
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err(TelemetryError(
            "metrics endpoint must be an HTTP(S) URL ending in /v1/metrics".into(),
        ));
    }
    let exporter = MetricExporter::builder()
        .with_http()
        .with_protocol(Protocol::HttpBinary)
        .with_endpoint(url.as_str())
        .with_timeout(Duration::from_secs(3))
        .build()
        .map_err(|error| TelemetryError(Box::new(error)))?;
    let reader = PeriodicReader::builder(exporter)
        .with_interval(Duration::from_secs(60))
        .build();
    Ok(Some(
        SdkMeterProvider::builder()
            .with_reader(reader)
            .with_resource(
                Resource::builder()
                    .with_service_name("pinvoyager-api")
                    .build(),
            )
            .build(),
    ))
}

/// Flush after the HTTP and photo workers have drained.
pub async fn shutdown_metrics(provider: Option<SdkMeterProvider>) {
    if let Some(provider) = provider {
        let result = tokio::task::spawn_blocking(move || provider.shutdown()).await;
        if !matches!(result, Ok(Ok(()))) {
            tracing::warn!("metrics exporter shutdown did not complete successfully");
        }
    }
}

#[cfg(test)]
#[path = "metrics_tests.rs"]
mod tests;
