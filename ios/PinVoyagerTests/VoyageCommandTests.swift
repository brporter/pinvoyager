import PinVoyagerData
import PinVoyagerDomain
import SwiftUI
import XCTest

@testable import PinVoyager

@MainActor
final class VoyageCommandTests: XCTestCase {
  func testEditorClosePromptsOnlyForChangesAndKeepRestoresTheWorkingCopy() async throws {
    let app = try await makeSettingsApp(unlockedWorkspace())
    let draft = VoyageDraft()
    let router = SceneRouter()
    var closed = 0
    let actions = VoyageEditorActions(draft: draft, model: app, router: router) { closed += 1 }
    draft.load(nil, model: app)
    draft.fields.description = nil
    XCTAssertTrue(draft.descriptionText.isEmpty)
    actions.close()
    XCTAssertEqual(closed, 1)
    draft.descriptionText = "Sunset"
    actions.close()
    XCTAssertTrue(draft.closeConfirmation)
    XCTAssertEqual(closed, 1)
    actions.continueEditing()
    XCTAssertFalse(draft.closeConfirmation)
    draft.showPrecision()
    XCTAssertTrue(draft.showingPrecision)
    draft.choosePrecision(.exact)
    actions.phaseChanged(.active, .background)
    try await awaitFeature { app.workspace?.scratch == draft.fields }
    actions.phaseChanged(.inactive, .active)
    draft.fields.title = "Western hills"
    actions.keep()
    try await awaitFeature { closed == 2 }
    let reopened = VoyageDraft()
    reopened.load(nil, model: app)
    XCTAssertEqual(reopened.fields.title, "Western hills")
    XCTAssertEqual(reopened.fields.granularity, .exact)
    XCTAssertEqual(reopened.descriptionText, "Sunset")
    VoyageEditorActions(draft: reopened, model: app, router: router) { closed += 1 }.discard()
    try await awaitFeature { closed == 3 }
    XCTAssertNil(app.workspace?.scratch)
    XCTAssertTrue(app.localVoyages.isEmpty)
  }

  func testEditorStaysOpenOnFailureAndStartsImportAfterSuccessfulSave() async throws {
    let app = try await makeSettingsApp(unlockedWorkspace())
    let draft = VoyageDraft()
    let router = SceneRouter()
    var closed = false
    let actions = VoyageEditorActions(draft: draft, model: app, router: router) { closed = true }
    draft.load(nil, model: app)
    actions.save()()
    try await awaitFeature { draft.fieldError != nil }
    XCTAssertFalse(closed)
    draft.fields.title = "Blue ridge"
    draft.descriptionText = "Looking across the valley"
    actions.save(addPhotos: true)()
    try await awaitFeature { closed }
    XCTAssertNil(router.ownerAction)
    let voyage = try XCTUnwrap(app.localVoyages.first)
    router.creationDismissed()
    XCTAssertEqual(router.ownerAction, .addPhotos(voyage.id))
  }

  func testManagementCancelResetsOrderAndBulkRemovalCanBeUndone() async throws {
    let state = workspaceWithPhotos(remote: true)
    let app = try await makeSettingsApp(state)
    let voyage = state.voyages[0]
    let ids = state.photos.map(\.id)
    let management = PhotoManagement()
    let actions = PhotoManagementActions(management: management, voyage: voyage, model: app)
    management.reconcile(ids)
    management.reorder()
    management.move(ids[1], by: -1)()
    XCTAssertEqual(management.arrangement.ids.first, ids[1])
    actions.cancelOrder()
    XCTAssertFalse(management.reordering)
    XCTAssertEqual(management.arrangement.ids, ids)
    management.reorder()
    management.move(ids[0], by: 1)()
    actions.saveOrder()
    try await awaitFeature { !management.reordering && !management.saving }
    actions.toggleSelection()
    XCTAssertTrue(management.selecting)
    XCTAssertEqual(management.arrangement.ids.first, ids[1])
    management.toggleSelection(ids[1])()
    management.confirmRemoval()
    XCTAssertTrue(management.removalConfirmation)
    XCTAssertTrue(management.removed.isEmpty)
    actions.removeSelected()
    try await awaitFeature { !management.saving && management.removed == [ids[1]] }
    XCTAssertEqual(app.workspace?.photos(for: voyage.id).map(\.id), [ids[0], ids[2]])
    actions.undoRemoval()
    try await awaitFeature { !management.saving && management.removed.isEmpty }
    actions.toggleSelection()
    XCTAssertFalse(management.selecting)
    XCTAssertTrue(management.arrangement.selected.isEmpty)
    XCTAssertEqual(Set(management.arrangement.ids), Set(ids))
    management.addPhotos()
    XCTAssertTrue(management.importing)
    XCTAssertNil(management.error)
  }
}

extension VoyageCommandTests {
  func testPhotoMenuPreservesGalleryAnchorAndAsksBeforeRemoving() async throws {
    let state = workspaceWithPhotos(remote: true)
    let model = try await makeSettingsApp(state)
    let id = state.voyages[0].id
    let actions = VoyageOwnerActions()
    let commands = VoyageOwnerCommands(actions: actions, id: id, model: model)
    let photo = state.photos[1]
    commands.openCluster([photo.id, state.photos[2].id])
    XCTAssertEqual(actions.galleryAnchor, photo.id)
    actions.showOnMap(photo.id)
    XCTAssertEqual(actions.selectedMapPhoto, photo.id)
    actions.openPhoto(state.photos[2])()
    XCTAssertNil(actions.galleryMembers)
    XCTAssertEqual(actions.galleryAnchor, state.photos[2].id)
    actions.recover(photo)()
    XCTAssertEqual(actions.recovering?.id, photo.id)
    actions.confirmRemoval(photo)()
    XCTAssertTrue(actions.removalPresented)
    actions.removalPresented = false
    commands.removePhoto()
    XCTAssertNil(actions.lastRemovedPhoto)
    XCTAssertTrue(model.workspace?.operations.isEmpty == true)
    actions.confirmRemoval(photo)()
    commands.removePhoto()
    XCTAssertFalse(actions.removalPresented)
    try await awaitFeature {
      actions.lastRemovedPhoto == photo.id
        && model.workspace?.canUndoPhotoRemoval([photo.id]) == true
    }
    commands.undoRemoval(photo.id)()
    try await awaitFeature {
      actions.lastRemovedPhoto == nil && model.workspace?.photos(for: id).count == 3
    }
    XCTAssertNil(actions.pollingState(id, workspace: nil))
    XCTAssertNil(model.error)
  }

  func testRemovingTheDownloadedCopyKeepsTheOriginalAndPublicVisibility() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    var state = workspaceWithPhotos(remote: true)
    state.voyages[0].confirmedPublished = true
    state.photos[0].offlineCopy = OfflinePhotoCopy(revision: "7", variants: [:], byteCount: 0)
    let app = try await makeSettingsApp(state, vault: FileVault(root: root))
    let id = state.voyages[0].id
    let actions = VoyageOwnerActions()
    let commands = VoyageOwnerCommands(actions: actions, id: id, model: app)
    commands.download()
    try await awaitFeature { app.error != nil }
    XCTAssertTrue(app.downloadingVoyages.isEmpty)
    app.error = nil
    actions.confirmDownloadRemoval()
    XCTAssertTrue(actions.removeDownload)
    XCTAssertNotNil(app.workspace?.photos(for: id).first?.offlineCopy)
    commands.removeDownload()
    try await awaitFeature { app.workspace?.photos(for: id).first?.offlineCopy == nil }
    XCTAssertEqual(app.workspace?.photos(for: id).first?.source, state.photos.first?.source)
    actions.confirmUnpublish()
    XCTAssertTrue(actions.unpublishConfirmation)
    commands.unpublish()
    try await awaitFeature {
      app.workspace?.operations.contains {
        if case .unpublish = $0.kind { return true }
        return false
      } == true
    }
    XCTAssertEqual(app.workspace?.voyages.first?.confirmedPublished, true)
    XCTAssertNil(app.error)
  }

  func testReviewCommandUpdatesThePresentedStatusAfterPersistence() async throws {
    let state = workspaceWithPhotos(remote: true)
    let id = state.voyages[0].id
    let model = try await makeSettingsApp(state)
    var queued = false
    let binding = Binding(get: { queued }, set: { queued = $0 })
    let submit = VoyageOwnerActions.submitReview(id, accepted: true, queued: binding, model: model)
    XCTAssertFalse(queued)
    submit()
    try await awaitFeature { queued }
    let stored = try await model.store.read(accountId: state.account.id)
    XCTAssertEqual(stored.publicationIntents.map(\.status), [.queued])
    XCTAssertFalse(stored.voyages[0].confirmedPublished)
  }
}
