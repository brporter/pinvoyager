//! Limits admission on the single API replica that owns the photo filesystem.

use std::{
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
};

use sqlx::PgPool;
use tokio::sync::Mutex;

use crate::{AppError, blocking::run_blocking_infallible, error::AppResult};

// Allow for all three output sizes at more than twice the decoded RGBA size,
// including the temporary output that will be renamed into place.
const VARIANT_WRITE_BUDGET: u64 = 64 * 1024 * 1024;

#[derive(Default)]
pub(crate) struct StorageBudget {
    admission: Mutex<()>,
    reserved: Arc<AtomicU64>,
}

pub(crate) struct Reservation {
    reserved: Arc<AtomicU64>,
    bytes: u64,
}

impl Drop for Reservation {
    fn drop(&mut self) {
        self.reserved.fetch_sub(self.bytes, Ordering::Relaxed);
    }
}

fn available_bytes(filesystem: &rustix::fs::StatVfs) -> AppResult<u64> {
    // Filesystems reporting no fixed inode limit still have a byte budget.
    if filesystem.f_files != 0 && filesystem.f_favail == 0 {
        return Err(AppError::InsufficientStorage);
    }
    Ok(filesystem.f_bavail.saturating_mul(filesystem.f_frsize))
}

impl StorageBudget {
    pub(crate) async fn reserve(
        &self,
        pool: &PgPool,
        directory: &Path,
        floor: u64,
        max_upload: u64,
    ) -> AppResult<Option<Reservation>> {
        if floor == 0 {
            return Ok(None);
        }
        let _admission = self.admission.lock().await;
        // Read in-flight reservations first. A request that commits a pending
        // photo during this check can then be counted twice, but never missed.
        let active = self.reserved.load(Ordering::Relaxed);
        let pending: i64 =
            sqlx::query_scalar("SELECT count(*) FROM photos WHERE variant_status = 'pending'")
                .fetch_one(pool)
                .await?;
        let path = directory.to_path_buf();
        let filesystem = run_blocking_infallible(move || rustix::fs::statvfs(path))
            .await?
            .map_err(AppError::internal)?;
        let available = available_bytes(&filesystem)?;
        self.reserve_bytes(available, floor, max_upload, pending as u64, active)
            .map(Some)
    }

    fn reserve_bytes(
        &self,
        available: u64,
        floor: u64,
        max_upload: u64,
        pending: u64,
        active: u64,
    ) -> AppResult<Reservation> {
        let incoming = max_upload.saturating_add(VARIANT_WRITE_BUDGET);
        let committed = pending.saturating_mul(VARIANT_WRITE_BUDGET);
        let after_existing = available
            .saturating_sub(floor)
            .saturating_sub(committed)
            .saturating_sub(active);
        if incoming > after_existing {
            return Err(AppError::InsufficientStorage);
        }
        self.reserved.fetch_add(incoming, Ordering::Relaxed);
        Ok(Reservation {
            reserved: Arc::clone(&self.reserved),
            bytes: incoming,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::photos::decode::testutil::ScratchDir;

    #[test]
    fn inode_exhaustion_blocks_admission_even_with_available_bytes() {
        let mut filesystem = rustix::fs::statvfs(".").expect("filesystem");
        filesystem.f_bavail = 64;
        filesystem.f_frsize = 4096;
        filesystem.f_files = 1024;
        filesystem.f_favail = 0;
        assert!(matches!(
            available_bytes(&filesystem),
            Err(AppError::InsufficientStorage)
        ));
        filesystem.f_files = 0;
        assert_eq!(
            available_bytes(&filesystem).expect("no inode limit"),
            64 * 4096
        );
        filesystem.f_files = 1024;
        filesystem.f_favail = 1;
        assert_eq!(
            available_bytes(&filesystem).expect("inode available"),
            64 * 4096
        );
    }

    #[test]
    fn durable_and_in_flight_work_both_count_against_the_floor() {
        let budget = StorageBudget::default();
        let upload = 1_024;
        let floor = 1_024;
        let bytes = upload + VARIANT_WRITE_BUDGET;
        let available = floor + VARIANT_WRITE_BUDGET + bytes;
        let reservation = budget
            .reserve_bytes(available, floor, upload, 1, 0)
            .expect("first");
        let occupied = budget.reserved.load(Ordering::Relaxed);
        assert!(matches!(
            budget.reserve_bytes(available, floor, upload, 1, occupied),
            Err(AppError::InsufficientStorage)
        ));
        drop(reservation);
        let occupied = budget.reserved.load(Ordering::Relaxed);
        assert!(
            budget
                .reserve_bytes(available, floor, upload, 1, occupied)
                .is_ok()
        );
        assert!(matches!(
            budget.reserve_bytes(available, floor, upload, 2, occupied),
            Err(AppError::InsufficientStorage)
        ));
    }

    #[sqlx::test]
    async fn upload_admission_refuses_an_exhausted_floor_before_writing(pool: PgPool) {
        let directory = ScratchDir::new("photo-space-budget");
        let budget = StorageBudget::default();
        assert!(matches!(
            budget.reserve(&pool, directory.path(), u64::MAX, 1).await,
            Err(AppError::InsufficientStorage)
        ));
        assert!(
            budget
                .reserve(&pool, directory.path(), 1, 1)
                .await
                .expect("free space")
                .is_some()
        );
        assert!(
            budget
                .reserve(&pool, &directory.path().join("missing"), 1, 1)
                .await
                .is_err()
        );
    }
}
