use crate::photo_voyage;
use std::sync::Arc;
use std::time::Duration;
use std::{fs, path::Path};

use super::*;
use crate::config::{AuthConfig, DatabaseConfig, PhotosConfig, ServerConfig, TelemetryConfig};
use crate::db::repo::{photos as photo_repo, users};
use crate::photos::decode::testutil::{ScratchDir, asymmetric_image};
use secrecy::SecretString;
use sqlx::{PgPool, postgres::PgPoolOptions};

/// The mapping the worker uses to pick a decoder. A value the column can
/// hold but this cannot resolve would make every photo of that format fail.
#[test]
fn every_stored_format_resolves() {
    for format in [
        ImageFormat::Jpeg,
        ImageFormat::Png,
        ImageFormat::WebP,
        ImageFormat::Heic,
    ] {
        let parsed = parse_format(format.as_str()).expect("round trips");
        assert_eq!(parsed, format);
    }
}

#[test]
fn an_unknown_format_is_refused_rather_than_guessed() {
    assert!(parse_format("gif").is_err());
    assert!(parse_format("").is_err());
}

/// Checks the three stored status strings: pending, ready, and failed.
#[test]
fn statuses_match_the_schema() {
    assert_eq!(STATUS_PENDING, "pending");
    assert_eq!(STATUS_READY, "ready");
    assert_eq!(STATUS_FAILED, "failed");
}

/// T7: a full queue makes the producer wait. It does not grow, and it does
/// not drop the job on the floor.
#[tokio::test]
async fn a_full_queue_applies_backpressure() {
    let (sender, mut receiver) = mpsc::channel(1);
    let queue = VariantQueue::from_sender(sender);

    queue
        .enqueue(VariantJob::new(Uuid::now_v7()))
        .await
        .expect("first job fits");

    // The second send cannot complete until something is taken off.
    let blocked = tokio::time::timeout(
        Duration::from_millis(100),
        queue.enqueue(VariantJob::new(Uuid::now_v7())),
    )
    .await;
    assert!(blocked.is_err(), "a full queue accepted a second job");

    // ...and it completes once there is room, rather than having failed.
    receiver.recv().await.expect("first job is still there");
    tokio::time::timeout(
        Duration::from_secs(5),
        queue.enqueue(VariantJob::new(Uuid::now_v7())),
    )
    .await
    .expect("space became available")
    .expect("the worker is still there");
}

/// A detached queue refuses work rather than swallowing it, so a test that
/// accidentally depends on variant generation fails loudly.
#[tokio::test]
async fn a_detached_queue_refuses_work() {
    let queue = VariantQueue::detached();
    assert!(
        queue
            .enqueue(VariantJob::new(Uuid::now_v7()))
            .await
            .is_err()
    );
}

#[tokio::test]
async fn a_queued_or_running_photo_has_one_live_claim() {
    let (sender, mut receiver) = mpsc::channel(2);
    let queue = VariantQueue::from_sender(sender);
    let id = Uuid::now_v7();
    queue
        .enqueue(VariantJob::new(id))
        .await
        .expect("initial queue");
    let active = receiver.recv().await.expect("claimed photo");
    queue
        .reserve()
        .await
        .expect("capacity")
        .send(VariantJob::new(id));
    queue
        .enqueue(VariantJob::new(id))
        .await
        .expect("recovery duplicate");
    assert!(receiver.try_recv().is_err());

    drop(active);
    queue
        .enqueue(VariantJob::new(id))
        .await
        .expect("claim released");
    assert_eq!(receiver.recv().await.expect("recovered").photo_id, id);
}

#[tokio::test]
async fn a_closed_receiver_releases_a_claim_from_a_waiting_sender() {
    let (sender, receiver) = mpsc::channel(1);
    let queue = VariantQueue::from_sender(sender);
    queue
        .enqueue(VariantJob::new(Uuid::now_v7()))
        .await
        .expect("fill the queue");
    let id = Uuid::now_v7();
    let send = {
        let queue = queue.clone();
        tokio::spawn(async move { queue.enqueue(VariantJob::new(id)).await })
    };
    tokio::time::timeout(Duration::from_secs(2), async {
        while !queue.claims.lock().expect("claims").contains(&id) {
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("producer is waiting with its claim");
    drop(receiver);
    let error = send
        .await
        .expect("producer exits")
        .expect_err("receiver closed");
    assert_eq!(error.0.photo_id, id);
    assert!(!queue.claims.lock().expect("claims").contains(&id));
}

#[test]
fn derive_writes_all_variants_from_one_original() {
    let subscriber = tracing_subscriber::fmt()
        .with_max_level(tracing::Level::TRACE)
        .with_test_writer()
        .finish();
    let _guard = tracing::subscriber::set_default(subscriber);
    let scratch = ScratchDir::new("worker-derive");
    let root = scratch.path();
    let hash = ContentHash::try_from("ab".repeat(32)).expect("valid fixture hash");
    let original = storage::original_path(root, &hash);
    fs::create_dir_all(original.parent().expect("sharded path has a parent"))
        .expect("valid test fixture");
    asymmetric_image(32, 24)
        .save_with_format(&original, image::ImageFormat::Jpeg)
        .expect("write original fixture");

    derive(root, &hash, ImageFormat::Jpeg, 80.0).expect("derive variants");

    for kind in VariantKind::ALL {
        let path = storage::variant_path(root, &hash, kind);
        assert!(path.is_file(), "missing {kind:?} variant at {path:?}");
        assert!(fs::metadata(path).expect("valid test fixture").len() > 0);
    }
}

#[test]
fn derive_returns_an_error_when_the_original_cannot_be_decoded() {
    let scratch = ScratchDir::new("worker-bad-original");
    let root = scratch.path();
    let hash = ContentHash::try_from("cd".repeat(32)).expect("valid fixture hash");
    let original = storage::original_path(root, &hash);
    fs::create_dir_all(original.parent().expect("sharded path has a parent"))
        .expect("valid test fixture");
    fs::write(&original, b"not an image").expect("valid test fixture");

    let error = derive(root, &hash, ImageFormat::Jpeg, 80.0)
        .expect_err("operation must reject the invalid fixture");

    assert!(matches!(error, AppError::Internal(_)));
}

#[test]
fn atomic_write_creates_directories_and_replaces_the_destination() {
    let scratch = ScratchDir::new("worker-atomic-write");
    let destination = scratch.path().join("nested/variant.webp");

    write_atomic(&destination, b"first").expect("first atomic write");
    write_atomic(&destination, b"replacement").expect("replace existing variant");

    assert_eq!(
        fs::read(destination).expect("valid test fixture"),
        b"replacement"
    );
}

#[test]
fn atomic_write_reports_when_the_parent_cannot_be_created() {
    let scratch = ScratchDir::new("worker-atomic-write-parent-error");
    let blocker = scratch.path().join("file");
    fs::write(&blocker, b"not a directory").expect("valid test fixture");
    let destination = blocker.join("variant.webp");

    let error = write_atomic(&destination, b"content")
        .expect_err("operation must reject the invalid fixture");

    assert!(matches!(error, AppError::Internal(_)));
}

#[test]
fn atomic_write_rejects_a_path_without_a_parent() {
    let error = write_atomic(Path::new("/"), b"content")
        .expect_err("operation must reject the invalid fixture");

    assert!(matches!(error, AppError::Internal(_)));
}

fn worker_config(root: &Path) -> Config {
    Config {
        server: ServerConfig::default(),
        database: DatabaseConfig {
            url: SecretString::from("postgres://unused"),
            max_connections: 1,
            min_connections: 0,
            acquire_timeout_secs: 1,
        },
        telemetry: TelemetryConfig::default(),
        auth: AuthConfig {
            base_url: "http://127.0.0.1:8080".parse().expect("valid base URL"),
            session: Default::default(),
            providers: Default::default(),
            dev_login: false,
        },
        photos: PhotosConfig {
            storage_root: root.to_path_buf(),
            ..PhotosConfig::default()
        },
    }
}

#[tokio::test]
async fn recovery_reports_database_failures_and_leaves_the_queue_untouched() {
    let pool = PgPoolOptions::new()
        .acquire_timeout(Duration::from_millis(20))
        .connect_lazy("postgres://nobody@127.0.0.1:1/none")
        .expect("valid lazy pool URL");
    let (sender, mut receiver) = mpsc::channel(1);

    recover(pool, &VariantQueue::from_sender(sender)).await;

    assert!(receiver.try_recv().is_err());
}

#[sqlx::test]
async fn recovery_returns_cleanly_when_no_photos_are_pending(pool: PgPool) {
    let (sender, mut receiver) = mpsc::channel(1);

    recover(pool, &VariantQueue::from_sender(sender)).await;

    assert!(receiver.try_recv().is_err());
}

async fn insert_pending_photo(pool: &PgPool) -> Uuid {
    let user = users::create(pool, None, None).await.expect("create owner");
    photo_repo::create(
        pool,
        &photo_repo::NewPhoto {
            voyage_id: photo_voyage::fixture_voyage(pool, user.id).await,
            owner_id: user.id,
            content_hash: format!("{:064x}", Uuid::now_v7().as_u128()),
            byte_size: 1,
            width: 1,
            height: 1,
            original_format: "jpeg".to_owned(),
            captured_at: None,
            latitude: None,
            longitude: None,
        },
    )
    .await
    .expect("create pending photo")
    .id
}

#[sqlx::test]
async fn recovery_enqueues_each_photo_that_is_still_pending(pool: PgPool) {
    let id = insert_pending_photo(&pool).await;
    let (sender, mut receiver) = mpsc::channel(1);

    recover(pool, &VariantQueue::from_sender(sender)).await;

    assert_eq!(receiver.recv().await.map(|job| job.photo_id), Some(id));
}

#[sqlx::test]
async fn recovery_stops_when_the_worker_queue_is_closed(pool: PgPool) {
    insert_pending_photo(&pool).await;
    let (sender, receiver) = mpsc::channel(1);
    drop(receiver);

    recover(pool, &VariantQueue::from_sender(sender)).await;
}

#[tokio::test]
async fn dispatch_stops_when_its_semaphore_is_closed() {
    let (_sender, receiver) = mpsc::channel(1);
    let permits = Arc::new(Semaphore::new(1));
    permits.close();

    dispatch(
        PgPoolOptions::new()
            .connect_lazy("postgres://nobody@127.0.0.1:1/none")
            .expect("valid lazy pool URL"),
        Arc::new(worker_config(Path::new("unused"))),
        receiver,
        permits,
    )
    .await;
}

#[tokio::test]
async fn dispatch_stops_when_every_queue_sender_is_dropped() {
    let (sender, receiver) = mpsc::channel(1);
    drop(sender);

    dispatch(
        PgPoolOptions::new()
            .connect_lazy("postgres://nobody@127.0.0.1:1/none")
            .expect("valid lazy pool URL"),
        Arc::new(worker_config(Path::new("unused"))),
        receiver,
        Arc::new(Semaphore::new(1)),
    )
    .await;
}

#[sqlx::test]
async fn dispatch_processes_queued_jobs_and_releases_their_permits(pool: PgPool) {
    let photo_id = insert_pending_photo(&pool).await;
    let scratch = ScratchDir::new("worker-dispatch");
    let config = Arc::new(worker_config(scratch.path()));
    let (sender, receiver) = mpsc::channel(1);
    sender
        .send(VariantJob::new(photo_id))
        .await
        .expect("queue the pending photo");
    drop(sender);
    let permits = Arc::new(Semaphore::new(1));

    dispatch(pool.clone(), config, receiver, permits.clone()).await;

    let _permit = tokio::time::timeout(Duration::from_secs(5), permits.acquire())
        .await
        .expect("worker finishes the queued job")
        .expect("worker does not close the semaphore");
    let photo = photo_repo::find_by_id(&pool, photo_id)
        .await
        .expect("read worker result")
        .expect("photo remains present");
    assert_eq!(photo.variant_status, STATUS_FAILED);
}

#[test]
fn queued_context_does_not_keep_the_upload_span_open() {
    use opentelemetry::trace::TracerProvider as _;
    use opentelemetry_sdk::trace::{InMemorySpanExporter, SdkTracerProvider};
    use tracing_subscriber::prelude::*;
    let exporter = InMemorySpanExporter::default();
    let provider = SdkTracerProvider::builder()
        .with_simple_exporter(exporter.clone())
        .build();
    let subscriber = tracing_subscriber::registry()
        .with(tracing_opentelemetry::layer().with_tracer(provider.tracer("queue-test")));
    let job = tracing::subscriber::with_default(subscriber, || {
        let producer = tracing::info_span!("upload-test");
        producer.in_scope(|| VariantJob::new(Uuid::now_v7()))
    });
    assert!(
        exporter
            .get_finished_spans()
            .expect("spans")
            .iter()
            .any(|s| s.name == "upload-test"),
        "request must finish while its job is still queued"
    );
    assert!(
        !exporter
            .get_finished_spans()
            .expect("spans")
            .iter()
            .any(|s| s.name == "photo.queue_wait")
    );
    drop(job);
    assert!(
        exporter
            .get_finished_spans()
            .expect("spans")
            .iter()
            .any(|s| s.name == "photo.queue_wait")
    );
    provider.shutdown().expect("shutdown");
}

#[sqlx::test]
async fn recovery_walks_every_page_without_a_restart(pool: PgPool) {
    let owner = users::create(&pool, None, None).await.expect("owner");
    let voyage = photo_voyage::fixture_voyage(&pool, owner.id).await;
    sqlx::query("INSERT INTO photos (id,owner_id,voyage_id,content_hash,byte_size,width,height,original_format) SELECT gen_random_uuid(),$1,$2,repeat('a',64),1,1,1,'jpeg' FROM generate_series(1,1001)")
        .bind(owner.id).bind(voyage).execute(&pool).await.expect("pending backlog");
    let (sender, mut receiver) = mpsc::channel(1001);
    recover(pool, &VariantQueue::from_sender(sender)).await;
    let mut ids = std::collections::HashSet::new();
    while let Ok(job) = receiver.try_recv() {
        assert!(ids.insert(job.photo_id));
    }
    assert_eq!(ids.len(), 1001);
}

#[sqlx::test]
async fn shutdown_drains_accepted_jobs_and_closes_the_queue(pool: PgPool) {
    let scratch = ScratchDir::new("worker-drain");
    let id = insert_pending_photo(&pool).await;
    let queue = spawn(pool.clone(), Arc::new(worker_config(scratch.path())));
    queue
        .enqueue(VariantJob::new(id))
        .await
        .expect("accepted job");
    queue.shutdown(Duration::from_secs(5)).await;
    assert!(queue.enqueue(VariantJob::new(id)).await.is_err());
    assert_eq!(
        photo_repo::find_by_id(&pool, id)
            .await
            .expect("query")
            .expect("photo")
            .variant_status,
        STATUS_FAILED
    );
    queue.shutdown(Duration::from_secs(1)).await;
    VariantQueue::detached().shutdown(Duration::ZERO).await;
}

#[tokio::test]
async fn a_shutdown_deadline_aborts_the_owned_task() {
    let (stop, _stopped) = watch::channel(false);
    let task = tokio::spawn(std::future::pending());
    let abort = task.abort_handle();
    let (sender, _receiver) = mpsc::channel(1);
    let queue = VariantQueue {
        lifecycle: Some(Arc::new(Lifecycle {
            stop,
            task: Mutex::new(Some(task)),
        })),
        ..VariantQueue::from_sender(sender)
    };
    queue.shutdown(Duration::from_millis(1)).await;
    assert!(abort.is_finished());
}

#[tokio::test(start_paused = true)]
async fn discovery_waits_for_startup_and_does_not_overlap_after_missed_ticks() {
    let (stop, stopped) = watch::channel(false);
    let (seen, mut starts) = mpsc::unbounded_channel();
    let finish = Arc::new(tokio::sync::Notify::new());
    let release = finish.clone();
    let run = tokio::spawn(periodically(
        stopped,
        Duration::from_secs(10),
        Duration::from_secs(60),
        async move || {
            seen.send(tokio::time::Instant::now()).expect("pass start");
            release.notified().await;
        },
    ));

    tokio::task::yield_now().await;
    tokio::time::advance(Duration::from_secs(9)).await;
    assert!(starts.try_recv().is_err());
    let first = starts.recv().await.expect("startup pass");
    tokio::time::advance(Duration::from_secs(185)).await;
    assert!(starts.try_recv().is_err(), "running pass is single flight");

    finish.notify_one();
    let next = starts.recv().await.expect("pass after the stall");
    assert!(next - first >= Duration::from_secs(185));
    finish.notify_one();
    let after_skip = starts.recv().await.expect("next scheduled pass");
    assert!(after_skip > next, "missed ticks do not replay in a burst");
    stop.send(true).expect("shutdown");
    run.await.expect("shutdown interrupts an active pass");
}

#[tokio::test]
async fn maintenance_and_processing_tolerate_a_closed_database() {
    let pool = PgPoolOptions::new()
        .connect_lazy("postgres://nobody@127.0.0.1:1/none")
        .expect("pool");
    pool.close().await;
    let config = worker_config(Path::new("unused"));
    maintain(&pool, &config).await;
    assert!(
        process(&pool, &config, &VariantJob::new(Uuid::now_v7()))
            .await
            .is_err()
    );
}

#[test]
fn atomic_variant_write_cleans_staging_bytes_if_rename_fails() {
    let scratch = ScratchDir::new("variant-rename-failure");
    let destination = scratch.path().join("thumb.webp");
    std::fs::create_dir(&destination).expect("block final rename");
    assert!(write_atomic(&destination, b"encoded bytes").is_err());
    assert_eq!(
        std::fs::read_dir(scratch.path())
            .expect("directory")
            .count(),
        1,
        "only the original obstruction remains"
    );
}

#[sqlx::test]
async fn cleanup_progresses_while_recovery_waits_for_queue_capacity(pool: PgPool) {
    let scratch = ScratchDir::new("cleanup-during-recovery");
    let mut blockers = pool.begin().await.expect("transaction");
    for _ in 0..4 {
        let id = insert_pending_photo(&pool).await;
        let photo = photo_repo::find_by_id(&pool, id)
            .await
            .expect("photo")
            .expect("present");
        photo_repo::lock_content(&mut blockers, &photo.content_hash)
            .await
            .expect("hold conversion");
        let hash = ContentHash::try_from(photo.content_hash).expect("hash");
        let path = storage::original_path(scratch.path(), &hash);
        fs::create_dir_all(path.parent().expect("parent")).expect("directories");
        asymmetric_image(2, 2)
            .save_with_format(path, image::ImageFormat::Jpeg)
            .expect("original");
    }
    let orphan = "f".repeat(64);
    sqlx::query("INSERT INTO photo_cleanup(content_hash) VALUES($1)")
        .bind(&orphan)
        .execute(&pool)
        .await
        .expect("cleanup record");
    let mut config = worker_config(scratch.path());
    config.photos.variant_concurrency = 1;
    config.photos.variant_queue_depth = 1;
    let queue = spawn(pool.clone(), Arc::new(config));
    let cleaned = tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            let pending: bool = sqlx::query_scalar(
                "SELECT EXISTS(SELECT 1 FROM photo_cleanup WHERE content_hash=$1)",
            )
            .bind(&orphan)
            .fetch_one(&pool)
            .await
            .expect("cleanup state");
            if !pending {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await;
    blockers.rollback().await.expect("release conversions");
    queue.shutdown(Duration::from_secs(5)).await;
    assert!(
        cleaned.is_ok(),
        "cleanup must run while recovery is blocked by a full queue"
    );
}

#[sqlx::test]
async fn failed_orphan_discovery_does_not_close_the_worker_pool(pool: PgPool) {
    struct RetryLog(Arc<tokio::sync::Notify>, Arc<tokio::sync::Notify>);
    impl std::io::Write for RetryLog {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            let line = String::from_utf8_lossy(bytes);
            if line.contains("orphan discovery will retry") {
                self.0.notify_one();
            } else if line.contains("orphan discovery pass") && line.contains("completed=true") {
                self.1.notify_one();
            }
            Ok(bytes.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    let observed = Arc::new(tokio::sync::Notify::new());
    let completed = Arc::new(tokio::sync::Notify::new());
    let writer = observed.clone();
    let successful = completed.clone();
    let subscriber = tracing_subscriber::fmt()
        .with_ansi(false)
        .with_writer(move || RetryLog(writer.clone(), successful.clone()))
        .finish();
    let _guard = tracing::subscriber::set_default(subscriber);
    let scratch = ScratchDir::new("worker-unreadable-content");
    fs::write(scratch.path().join("originals"), b"obstructed").expect("obstruction");
    let mut config = worker_config(scratch.path());
    config.photos.orphan_scan_interval_secs = MAINTENANCE_INTERVAL.as_secs();
    tokio::time::pause();
    let queue = spawn(pool, Arc::new(config));
    tokio::task::yield_now().await;
    tokio::time::advance(Duration::from_secs(16)).await;
    tokio::time::resume();
    tokio::time::timeout(Duration::from_secs(5), observed.notified())
        .await
        .expect("failed scan logged");
    fs::remove_file(scratch.path().join("originals")).expect("clear obstruction");
    tokio::time::pause();
    tokio::time::advance(MAINTENANCE_INTERVAL).await;
    tokio::time::resume();
    tokio::time::timeout(Duration::from_secs(5), completed.notified())
        .await
        .expect("next scheduled scan succeeded");
    queue
        .enqueue(VariantJob::new(Uuid::now_v7()))
        .await
        .expect("accepts work");
    queue.shutdown(Duration::from_secs(5)).await;
}
