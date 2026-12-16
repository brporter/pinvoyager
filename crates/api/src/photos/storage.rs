//! Content-addressed storage on disk.
//!
//! Paths are derived from a SHA-256 of the content, sharded two levels so no
//! directory grows unbounded:
//!
//! ```text
//! {root}/originals/{aa}/{bb}/{full-hash}
//! {root}/variants/{aa}/{bb}/{full-hash}.{variant}.webp
//! ```
//!
//! Paths use validated 64-character hexadecimal content hashes and supported
//! variant names; original filenames do not become storage path components.

use std::io::Read as _;
use std::path::{Path, PathBuf};

use sha2::{Digest as _, Sha256};

use crate::photos::{PhotoError, VariantKind};

/// Subdirectories beneath the configured storage root. Siblings rather than
/// nested so a variant sweep never has to walk past an original.
const ORIGINALS_DIR: &str = "originals";
const VARIANTS_DIR: &str = "variants";

/// Every variant is WebP (D9), so the extension is a constant rather than
/// something derived from the source format.
const VARIANT_EXTENSION: &str = "webp";

/// SHA-256 hex length. The first two pairs of characters select the shard directories.
const HASH_HEX_LEN: usize = 64;
const SHARD_WIDTH: usize = 2;

/// Buffer size used while streaming file contents into the hash.
const HASH_CHUNK_BYTES: usize = 64 * 1024;

/// Hex-encoded SHA-256 of the original bytes. The dedup key and the path stem.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ContentHash(String);

impl TryFrom<String> for ContentHash {
    type Error = crate::AppError;
    fn try_from(value: String) -> Result<Self, Self::Error> {
        if value.len() != HASH_HEX_LEN
            || !value
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err(crate::AppError::Internal("invalid stored SHA-256".into()));
        }
        Ok(Self(value))
    }
}

impl ContentHash {
    /// Hashes a file's contents. CPU-bound on large files — call under
    /// `spawn_blocking`.
    pub fn of_file(path: &Path) -> Result<Self, PhotoError> {
        Self::read_file(path).map_err(PhotoError::Storage)
    }

    /// Keep the I/O error available to readers that distinguish a missing file
    /// from other storage failures, such as the owner download manifest.
    pub(crate) fn read_file(path: &Path) -> std::io::Result<Self> {
        let mut file = std::fs::File::open(path)?;

        // Hash in fixed-size chunks without buffering the entire upload.
        let mut hasher = Sha256::new();
        let mut buffer = vec![0u8; HASH_CHUNK_BYTES];

        loop {
            let read = file.read(&mut buffer)?;
            if read == 0 {
                break;
            }
            hasher.update(&buffer[..read]);
        }

        Ok(ContentHash(hex::encode(hasher.finalize())))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// Construction guarantees ASCII hex, so these byte offsets are valid UTF-8 boundaries.
fn shards(hash: &ContentHash) -> (&str, &str) {
    (
        &hash.0[..SHARD_WIDTH],
        &hash.0[SHARD_WIDTH..SHARD_WIDTH * 2],
    )
}

/// Where the original bytes live.
pub fn original_path(root: &Path, hash: &ContentHash) -> PathBuf {
    let (aa, bb) = shards(hash);
    root.join(ORIGINALS_DIR)
        .join(aa)
        .join(bb)
        .join(hash.as_str())
}

/// Where a derived variant lives.
pub fn variant_path(root: &Path, hash: &ContentHash, kind: VariantKind) -> PathBuf {
    let (aa, bb) = shards(hash);

    // Built as one filename rather than with `set_extension`, which would treat
    // the `.thumb` as the extension and replace it.
    let name = format!("{}.{}.{VARIANT_EXTENSION}", hash.as_str(), kind.as_str());

    root.join(VARIANTS_DIR).join(aa).join(bb).join(name)
}

/// Moves a temporary upload to its content-hash path. If the destination
/// already exists, discards the temporary file. A cross-filesystem rename
/// uses a staged copy; other filesystem failures return `PhotoError`.
#[tracing::instrument(name = "photo.store", skip_all, err)]
pub async fn commit_original(
    root: &Path,
    temp_path: &Path,
    hash: &ContentHash,
) -> Result<(), PhotoError> {
    let destination = original_path(root, hash);

    if let Some(parent) = destination.parent() {
        tokio::fs::create_dir_all(parent)
            .await
            .map_err(PhotoError::Storage)?;
    }

    // The dedup path. Checked before the rename rather than after a failure,
    // because on Unix `rename` silently overwrites and would give us no signal
    // at all.
    //
    // There is a race here and it is benign: two uploaders of the same bytes
    // can both see "absent" and both rename. `rename` is atomic, the loser's
    // bytes are byte-identical to the winner's, and any reader sees one
    // complete file throughout. That is the property content addressing buys.
    if tokio::fs::try_exists(&destination)
        .await
        .map_err(PhotoError::Storage)?
    {
        discard_temp(temp_path).await;
        return Ok(());
    }

    match tokio::fs::rename(temp_path, &destination).await {
        Ok(()) => Ok(()),
        Err(err) => recover_failed_rename(temp_path, &destination, err).await,
    }
}

/// Selects the safe response to a failed rename: copy across filesystems, or
/// return every other filesystem error to the caller.
async fn recover_failed_rename(
    temp_path: &Path,
    destination: &Path,
    err: std::io::Error,
) -> Result<(), PhotoError> {
    if is_cross_device(&err) {
        copy_across_filesystems(temp_path, destination).await
    } else {
        Err(PhotoError::Storage(err))
    }
}

/// Detects a cross-filesystem rename error using its kind or EXDEV code.
fn is_cross_device(err: &std::io::Error) -> bool {
    // `raw_os_error` is checked alongside the kind because `CrossesDevices` is
    // a recent mapping and a platform that has not adopted it reports `Other`.
    // EXDEV is 18 on Linux and on macOS.
    matches!(err.kind(), std::io::ErrorKind::CrossesDevices) || err.raw_os_error() == Some(18)
}

/// Copy-and-unlink fallback for the cross-filesystem case.
///
/// The copy lands on a staging name *in the destination directory* and is then
/// renamed into place, so a reader never observes a partially written original
/// at a content-addressed path. Copying straight onto the final path would
/// leave a truncated file behind if the process died mid-copy, and its path
/// would claim a hash its contents do not have — the one thing content
/// addressing must never allow.
async fn copy_across_filesystems(temp_path: &Path, destination: &Path) -> Result<(), PhotoError> {
    tracing::warn!(
        temp = %temp_path.display(),
        destination = %destination.display(),
        "upload staging directory is on a different filesystem from the photo \
         storage root; every upload is being copied rather than renamed. Point \
         the upload temp directory inside the storage root."
    );

    let staging =
        destination.with_file_name(format!(".incoming-{}", uuid::Uuid::now_v7().simple()));

    tokio::fs::copy(temp_path, &staging)
        .await
        .map_err(PhotoError::Storage)?;

    if let Err(err) = tokio::fs::rename(&staging, destination).await {
        discard_temp(&staging).await;
        return Err(PhotoError::Storage(err));
    }

    discard_temp(temp_path).await;
    Ok(())
}

/// Removes an original and its variants.
///
/// **Only safe when no `photos` row still references the hash.** Deduplication
/// means two users can share one file; an unqualified unlink here would delete
/// another user's photograph. After row deletion commits, `cleanup::clean`
/// opens a new transaction, locks the content hash, and checks references.
/// That transaction must retain the lock until removal finishes.
pub fn remove_content(root: &Path, hash: &ContentHash) -> Result<(), PhotoError> {
    // Variants first. If the process dies between the two, what is left is an
    // original with no variants — which the worker can regenerate — rather than
    // variants with no original, which nothing can.
    for kind in VariantKind::ALL {
        remove_if_present(&variant_path(root, hash, kind))?;
    }

    remove_if_present(&original_path(root, hash))?;

    // Keep shard directories so their removal cannot race with an upload.
    Ok(())
}

/// File maintenance tolerates concurrent removals. Other I/O failures must
/// reach the caller so the operation can be retried and reported.
pub(super) fn if_present<T>(result: std::io::Result<T>) -> std::io::Result<Option<T>> {
    match result {
        Ok(value) => Ok(Some(value)),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

/// Unlinks a path, treating "already gone" as success.
///
/// A photo deleted before its variants were generated has none, and a delete
/// retried after a partial failure finds some of them missing. Both are
/// ordinary, and neither should stop the rest of the removal.
fn remove_if_present(path: &Path) -> Result<(), PhotoError> {
    if_present(std::fs::remove_file(path)).map_err(PhotoError::Storage)?;
    Ok(())
}

/// Drops a temporary file, logging rather than failing.
///
/// A leftover temp file is a wasted block, not a broken upload: the bytes are
/// already safely at their content-addressed path by the time this is called,
/// so turning a failed unlink into an error would fail an upload that
/// completely succeeded.
async fn discard_temp(path: &Path) {
    if let Err(err) = tokio::fs::remove_file(path).await
        && err.kind() != std::io::ErrorKind::NotFound
    {
        tracing::warn!(
            path = %path.display(),
            error = %err,
            "could not remove a temporary upload file"
        );
    }
}

#[cfg(test)]
#[path = "storage_tests.rs"]
mod tests;
