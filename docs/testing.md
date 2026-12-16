# Tests and coverage

The native Swift package and Xcode project add domain, persistence, media,
transport, synchronization, main-actor model, and simulator UI suites. Run
`ios/Scripts/test.sh` with full Xcode selected; see [iOS setup](ios-running.md)
for signed Keychain tests and complete production Swift coverage. The script
requires 100% executable-line coverage across production Swift, including
native adapters and UI. Physical-device/system acceptance remains unfinished.
[Implementation status](ios-implementation.md) records test results and release
requirements for the native client and implemented backend protocol.

The backend has Rust unit tests, PostgreSQL-backed API integration tests, native
image regression fixtures, and trace/export tests. Frontend tests use Vitest,
Testing Library, jsdom, and a MapLibre substitute. JSON fixture contracts connect
backend response examples to handwritten frontend types.

## Commands

Start PostgreSQL and install native dependencies as described in
[running locally](running.md). From the repository root:

```sh
export DATABASE_URL='postgres://pinvoyager:pinvoyager@localhost:5432/pinvoyager'
export SQLX_OFFLINE=true
cargo fmt --check
cargo clippy --all-targets -- -D warnings
RUSTDOCFLAGS='-D warnings' cargo doc --no-deps
cargo test
python3 -B -m unittest discover -s dev -p 'test_*.py'
python3 dev/rust_coverage.py
cargo test --release --test auth_build_mode --test admin_cli

npm --prefix web run format:check
npm --prefix web run typecheck
npm --prefix web run lint
npm --prefix web run test -- --coverage
npm --prefix web run build
```

`python3 dev/rust_coverage.py` runs the Rust gate. Use Rust 1.99.1 and
`cargo-llvm-cov` 0.9.1 to match CI. The script invokes the `cargo coverage`
alias for workspace tests and LLVM’s 95% function and region minimums, then
exports `backend-coverage.lcov`. Every executable source line must have a hit.
The checker combines all LCOV `DA` records for each file and line number.
It also rejects an empty report and checks for missing production modules
that define functions. The checker’s tests live in `dev/test_rust_coverage.py`.

LLVM’s raw summary can show a lower line percentage when the same function
is compiled for several test binaries or generic types. A unit test and an
integration test can exercise different lines of the same function. The
source-line gate counts each location once across all runs and lists every
uncovered location. The raw summary remains visible for diagnostics.
Stable Rust lacks nightly branch instrumentation. Test both outcomes of
meaningful conditionals.

Frontend coverage requires 95% statements,
branches and functions, and 100% lines across production TypeScript modules. Its
exclusions cover declarations, tests, fixtures, mocks, and test setup, not
production features. No production instrumentation exclusion is configured.

The release-only forging check runs with debug assertions disabled even when the
test configuration enables development login. On macOS, if the release build fails
to load a compiler plugin with `mis-aligned LINKEDIT string pool`, run
`CARGO_PROFILE_RELEASE_STRIP=none SQLX_OFFLINE=true cargo test --release --test auth_build_mode`.
Disabling symbol stripping avoids the compiler-plugin loading issue without
changing the build's authentication restrictions. The repository's `photo-perf`
profile uses the same stripping workaround.

## Focused suites

Test filenames without a directory are relative to `crates/api/tests/`, except
`telemetry_tests.rs`, which is in `crates/api/src/`.

| Area | Command or tests | Behavior exercised |
| --- | --- | --- |
| Upload and readiness | `npm --prefix web run test:regression` | Creation validation, per-file state, transfer failures, pending-to-ready polling, and first voyage visit. |
| Native images | `crates/api/src/http/photos_tests.rs`, `crates/api/tests/photos_recovery.rs` | HEIC ingestion/conversion, corrupt inputs, variants, and pending recovery. |
| Privacy and ownership | `crates/api/tests/photo_ownership.rs`, `photos_public_access.rs`, `voyages_granularity.rs`, `discover_map.rs` | Voyage membership, draft visibility, authorized variants, rounding, and discovery data. |
| Site administration | `admin.rs`, `admin_cli.rs`, `auth_tokens.rs`, `auth_flow.rs`, `http/auth_tests.rs`, `web/src/screens/__tests__/Admin.test.tsx` | UUID operator grants, provider emails never granting roles, optional development grants, roles, suspension and sign-in/link rejection, account/voyage pagination, storage accounting, deletion/shared-file cleanup, concurrency, and modal confirmation for every action. |
| Authentication and names | `auth_flow.rs`, `auth_tokens.rs`, `auth_build_mode.rs`, `auth/dev_tests.rs`, `display_names.rs` | Shared provider/forged sign-in policy, atomic rollback, session contracts, release-build bypass exclusion, identity linkage, unique names, aliases, and public profiles. |
| Native session rejection | `native_session_guards.rs` | Idle and absolute expiry remove native sessions; suspended accounts and malformed bearer credentials return 401 on public routes instead of falling back to anonymous access. Enabling an account restores access through its still-valid session. |
| Deletion proof rollback | `native_deletion.rs::a_non_apple_proof_cannot_replace_apple_revocation_or_consume_valid_proofs` | A Microsoft proof cannot replace the required Apple proof. Rejection creates no deletion receipt and consumes neither proof; a corrected request can reuse the preparation key and primary proof. |
| Legacy photo deletion | `legacy_photo_deletion.rs::browser_photo_deletion_enforces_ownership_and_defers_file_cleanup` | A browser cookie can delete an owned photo without native headers. Foreign and repeated deletions return 404; successful deletion returns 204 and queues file cleanup without removing the voyage or synchronously removing the original. |
| API shapes | `api_fixtures.rs`, `web/src/api/__tests__/contract.test.ts` | Representative response fixtures and frontend type compatibility. |
| Tracing | `image_tracing.rs`, `telemetry_tests.rs` | Request/worker context, span attribution, export configuration, and shutdown. |
| Image performance | [Photo benchmark](photo-performance.md) | Opt-in large-image timing and saved-baseline comparisons. |

Native HEIC decode/probe tests use committed RGB/RGBA fixtures, so they require a
decoder but no encoder plugin. Photo fixture provenance is documented in
[`crates/api/tests/fixtures/README.md`](../crates/api/tests/fixtures/README.md). The
large-image performance test is ignored during ordinary test and coverage runs; its
tests of span attribution and timing comparisons run in the ordinary suite.

## What automated component tests establish

Component tests check state, DOM output, accessibility labels, focus-restoration calls,
query behavior, and configured map options. The substitutes do not render WebGL, fetch
real tiles, place dialogs above page content as a browser does, or verify native image
decoding and clipboard permissions. Check these behaviors in a real browser and test
provider sign-in with live credentials; component tests do not verify them. Backend
integration tests require PostgreSQL and the native image libraries.

## Fixtures, configuration, and CI

Ordinary `cargo test --test api_fixtures` compares real responses with committed
JSON after normalizing generated IDs and timestamps; it does not rewrite files.
To refresh the contract intentionally, run:

```sh
PINVOYAGER_UPDATE_FIXTURES=1 cargo test --test api_fixtures
npm --prefix web run test -- src/api/__tests__/contract.test.ts
```

Review the JSON changes. SQL metadata is separate: after checked queries change,
run `cargo sqlx prepare --workspace -- --all-targets` against a migrated database.
Config unit tests use explicit Figment sources, independent of the shell's
application environment. Signal tests send SIGINT/SIGTERM to a child process
after its readiness message; they do not signal the shared test runner.

`projectionBoundary.test.ts` compares geometry against the installed MapLibre
transform and Mercator projection. It does not require WebGL. Component tests
continue to use the map substitute for DOM and interaction checks.

`.github/workflows/verify.yml` runs web formatting, types, lint, coverage, and
build, plus Rust formatting, Clippy, and database/native-image coverage on stable
Rust. CI also runs non-UI Swift package and application tests through
`IOS_UI_TESTS=0 ios/Scripts/test.sh`. iOS UI tests are temporarily local-only
because hosted simulator runs are unreliable. CI requires 100% aggregate executable line coverage across app and package sources. See
[iOS test commands](ios-running.md) for both modes. CI retains coverage reports
as workflow artifacts.

PRs run verification and build both container images. After a successful merge,
the publishing workflow verifies the PR and its required check before pushing
both images to GHCR.

Both workflows select JavaScript actions that declare the Node.js 24 runtime:
`actions/checkout@v5`, `actions/setup-node@v5`, `actions/upload-artifact@v6`,
`Swatinem/rust-cache@v2`, `docker/setup-buildx-action@v4`, `docker/login-action@v4`,
and `docker/build-push-action@v7`. The Rust toolchain action uses composite steps.
The web build separately selects Node.js 24 through `setup-node`'s `node-version`;
that input controls build commands, not the runtime of other actions. See
[GitHub's Node.js 20 migration guidance](https://github.blog/changelog/2025-09-19-deprecation-of-node-20-on-github-actions-runners/).

The shared database used by `crates/api/tests/integration.rs::pool` is migrated
before each pool is returned. These tests therefore run against a fresh CI
database as well as an already migrated local database; mutations still roll
back their transactions. The separate empty-database migration test verifies
bootstrap in its own temporary database.

Production publishing uses `Dockerfile`, which builds both Rust binaries with
`cargo build --release --locked --bins` and explicitly disables release debug
assertions. `checks.yml` tests `auth_build_mode` and `admin_cli` in release mode
before `deploy.yml` publishes either image. The web Dockerfile runs the Vite
production build; the development sign-in form is excluded by `import.meta.env.DEV`.


## Regression checks for navigation, cleanup, and shutdown

`web/src/screens/__tests__/Upload.test.tsx` verifies that selecting another upload
URL cancels active work, discards queued files, resets the destination, and ignores
late creation replies. `VoyageUploadFlow.test.tsx` verifies that creating a draft
preserves its trace through upload. `AuthProviderCallbacks.test.tsx` and
`shell/__tests__/AccountMenu.test.tsx` cover logout failure propagation and retry.
Fetch and XHR error parsing retain the cases in the two API client test suites.

`crates/api/src/http/mod_tests.rs` checks that HTTP shutdown closes the listener,
allows active requests to finish within the timeout, and drops both blocked handlers
and streamed bodies at the deadline. The stalled-upload test uses the current
voyage-scoped upload route. `photos_recovery.rs` checks that a delayed failure cannot
replace a successful conversion. `photos/cleanup_tests.rs` checks that a page of
1,000 failed removals cannot prevent a newer record from being processed.

`photos/account_storage_tests.rs` covers the 60-second cache lifetime, 256-account
capacity, paged measurement beyond 1,000 hashes, and uncached errors. `tests/admin.rs`
checks cache reuse across list/detail requests and current authorization. Account
summary queries and `/api/me` retain their existing response fixtures.

## Review regression coverage

`http/photos_tests.rs::photo_deletion_queues_files_without_removing_them_in_the_request`,
`http/voyages_tests.rs::deleting_a_voyage_deletes_photos_but_preserves_shared_storage`,
and `tests/admin.rs::deletion_removes_account_data_and_unshared_files_but_reserves_names`
verify that deletion returns after database commit while files remain queued, then
exercise background cleanup and shared-content retention.

`http/photos_tests.rs::canceling_an_upload_removes_its_partially_written_file`
cancels an upload only after bytes reach disk and waits for removal.
`photos/temporary_tests.rs` checks lease lifetime through blocking work, filesystem
errors, and symlink preservation. `photos/cleanup_tests.rs::sweep_removes_only_stale_unlocked_upload_files`
checks age, naming, and active-file locks. `photos/account_storage_tests.rs` blocks
one account's measurement and verifies cached/unrelated reads proceed, duplicate
requests share a result, and cancellation releases the account lock.

The callback tests assert supported existing-account recovery instructions; the
OIDC issue-time comments document the verifier's existing policy. The RustRover
launch configuration uses the argument-free API command; the CLI tests continue
to verify rejection of the retired administrator flag.

## Orphan recovery and suspension races

`http/photos_tests.rs::failed_photo_insert_leaves_disk_bytes_until_the_orphan_age_expires`
forces an insert failure after the disk write, verifies that no conversion is
queued, and checks that cleanup preserves recent bytes and removes them after
24 hours. `photos/cleanup_tests.rs::orphan_sweep_removes_old_unreferenced_files_only`
covers originals, variants without originals, recent files, referenced content,
and unrelated filenames. `photos/orphans_tests.rs` covers the strict age boundary,
canonical paths, symlinks, scan/database errors, and uploads adopting or replacing
bytes while cleanup waits for the content lock.

`photos/worker_tests.rs::cleanup_progresses_while_recovery_waits_for_queue_capacity`
blocks conversions and fills the queue, then verifies that deletion cleanup still
runs. Shutdown retains ownership of both periodic tasks.

`tests/admin.rs::suspension_rejects_mutations_authenticated_before_the_body_arrives`
pauses JSON bodies after authentication, suspends and unpublishes the owner, then
expects 403 for publication, creation, reordering, and display-name changes.
The photo/voyage handler suites also verify deletion with an already-authenticated
caller whose account has since been suspended. Frontend sign-in tests assert
private-draft wording; API hook tests verify a single active-list refetch per edit.
