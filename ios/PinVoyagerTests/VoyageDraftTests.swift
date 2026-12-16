import PinVoyagerData
import PinVoyagerDomain
import XCTest

@testable import PinVoyager

@MainActor
final class VoyageDraftTests: XCTestCase {
  func testCreatingWithPhotosDefersNavigationUntilTheEditorCloses() async throws {
    let app = try await makeSettingsApp(unlockedWorkspace())
    let draft = VoyageDraft()
    let router = SceneRouter()
    draft.load(nil, model: app)
    XCTAssertFalse(draft.dirty)
    draft.fields.title = "First day"
    draft.fields.description = "Walk by the river"
    XCTAssertTrue(draft.dirty)
    let saved = await draft.save(app, router: router, workingCopyOnly: false, addPhotos: true)
    XCTAssertTrue(saved)
    XCTAssertFalse(draft.saving)
    XCTAssertNil(draft.fieldError)
    let voyage = try XCTUnwrap(app.localVoyages.first)
    XCTAssertEqual(voyage.fields.title, draft.fields.title)
    XCTAssertNil(router.ownerAction)
    router.creationDismissed()
    XCTAssertEqual(router.ownerAction, .addPhotos(voyage.id))
    XCTAssertEqual(router.voyagePath, [.localVoyage(voyage.id)])
    let duplicate = await draft.save(app, router: router, workingCopyOnly: false)
    XCTAssertFalse(duplicate)
    XCTAssertEqual(app.localVoyages.count, 1)
  }

  func testAutosaveCoalescesEditsAndNavigationFlushesTheLastTitle() async throws {
    let app = try await makeSettingsApp(unlockedWorkspace())
    let draft = VoyageDraft()
    draft.load(nil, model: app)
    draft.fields.title = "First"
    draft.schedulePersistence(app)
    draft.fields.title = "Second"
    draft.schedulePersistence(app)
    for _ in 0..<100 where app.workspace?.scratch?.title != "Second" {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertEqual(app.workspace?.scratch?.title, "Second")
    draft.fields.title = "Last"
    draft.schedulePersistence(app)
    try await draft.saveBeforeNavigation(app)
    let reopened = VoyageDraft()
    reopened.load(nil, model: app)
    XCTAssertEqual(reopened.fields, draft.fields)
    let removed = await reopened.discard(app)
    XCTAssertTrue(removed)
    reopened.disappear(app)
    XCTAssertNil(app.workspace?.scratch)
    XCTAssertTrue(app.localVoyages.isEmpty)
  }

  func testWorkingCopySurvivesReopeningWithoutChangingLiveVoyageOrSyncQueue() async throws {
    let state = workspaceWithPhotos(remote: true)
    let voyage = state.voyages[0]
    let app = try await makeSettingsApp(state)
    let draft = VoyageDraft()
    draft.load(voyage, model: app)
    XCTAssertFalse(draft.dirty)
    draft.fields.description = "Private edits"
    draft.load(voyage, model: app)
    let saved = await draft.save(app, router: SceneRouter(), workingCopyOnly: true)
    XCTAssertTrue(saved)
    XCTAssertEqual(app.localVoyages.first?.fields, voyage.fields)
    XCTAssertTrue(app.workspace?.operations.isEmpty == true)
    let reopened = VoyageDraft()
    reopened.load(voyage, model: app)
    XCTAssertEqual(reopened.fields.description, "Private edits")
    XCTAssertTrue(reopened.dirty)
    let applied = await reopened.save(app, router: SceneRouter(), workingCopyOnly: false)
    XCTAssertTrue(applied)
    XCTAssertEqual(app.localVoyages.first?.fields, draft.fields)
    XCTAssertTrue(app.workspace?.workingCopies.isEmpty == true)
  }

  func testInvalidDraftCanBeCorrectedOrKeptLocally() async throws {
    let app = try await makeSettingsApp(unlockedWorkspace())
    let draft = VoyageDraft()
    draft.load(nil, model: app)
    let empty = await draft.save(app, router: SceneRouter(), workingCopyOnly: false)
    XCTAssertFalse(empty)
    XCTAssertNotNil(draft.fieldError)
    XCTAssertFalse(draft.saving)
    draft.fields.title = "Try again"
    let kept = await draft.keep(app)
    XCTAssertTrue(kept)
    XCTAssertEqual(app.workspace?.scratch, draft.fields)
    XCTAssertTrue(app.localVoyages.isEmpty)
  }

  func testAutomaticSaveOnDisappearDoesNotRunForAnAlreadyDiscardedDraft() async throws {
    let app = try await makeSettingsApp(unlockedWorkspace())
    let draft = VoyageDraft()
    draft.load(nil, model: app)
    draft.fields.description = "Notes"
    draft.disappear(app)
    for _ in 0..<100 where app.workspace?.scratch == nil {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertEqual(app.workspace?.scratch, draft.fields)
    let discarded = await draft.discard(app)
    XCTAssertTrue(discarded)
    draft.disappear(app)
    XCTAssertNil(app.workspace?.scratch)
  }

  func testAccountReplacementAndLockPreventWritingThroughAnOldEditor() async throws {
    let state = unlockedWorkspace()
    let app = try await makeSettingsApp(state)
    let draft = VoyageDraft()
    draft.load(nil, model: app)
    draft.fields.title = "Do not copy"
    app.activeAccountId = UUID()
    do {
      try await draft.saveBeforeNavigation(app)
      XCTFail("Cross-account save should fail")
    } catch WorkspaceError.locked {}
    let saved = await draft.keep(app)
    XCTAssertFalse(saved)
    let discarded = await draft.discard(app)
    XCTAssertFalse(discarded)
    app.activeAccountId = state.account.id
    try await app.repository.lock(accountId: state.account.id)
    let locked = await draft.keep(app)
    XCTAssertFalse(locked)
    XCTAssertNotNil(draft.fieldError)
    let lockedDiscard = await draft.discard(app)
    XCTAssertFalse(lockedDiscard)
    let persisted = try await app.store.read(accountId: state.account.id)
    XCTAssertNil(persisted.scratch)
  }
}
