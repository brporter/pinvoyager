import PinVoyagerDomain
import SwiftUI
import XCTest

@testable import PinVoyager

@MainActor
final class VoyageRenderingTests: XCTestCase {
  private func render<V: View>(
    _ view: V,
    app: AppModel,
    router: SceneRouter = SceneRouter(),
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    let host = UIHostingController(rootView: view.environment(app).environment(router))
    let size = CGSize(width: 430, height: 932)
    host.view.frame = CGRect(origin: .zero, size: size)
    host.view.layoutIfNeeded()
    let fit = host.sizeThatFits(in: size)
    XCTAssertGreaterThan(fit.height, 0, file: file, line: line)
    XCTAssertGreaterThan(fit.width, 0, file: file, line: line)
  }

  func testGallerySelectionAndZoomIgnoreDelayedCallbacksFromPreviousPages() {
    let first = UUID()
    let next = UUID()
    let gallery = GalleryNavigation(ids: [first, next], selectedId: first)
    let selection = gallery.selection
    let oldPage = gallery.zoom(for: first)
    let nextPage = gallery.zoom(for: next)
    oldPage.updateGalleryZoom(true)
    XCTAssertTrue(oldPage.wrappedValue)
    XCTAssertFalse(nextPage.wrappedValue)
    selection.wrappedValue = next
    XCTAssertFalse(gallery.zoomed)
    oldPage.updateGalleryZoom(true)
    XCTAssertFalse(gallery.zoomed)
    nextPage.wrappedValue = true
    selection.wrappedValue = nil
    XCTAssertEqual(selection.wrappedValue, next)
    XCTAssertTrue(nextPage.wrappedValue)
    gallery.refresh([first])
    XCTAssertFalse(nextPage.wrappedValue)
    XCTAssertEqual(selection.wrappedValue, first)
  }

  func testPublicOwnerScreensPreserveLocationMetadataAndDoNotPublishEdits() async throws {
    var state = workspaceWithPhotos(remote: true)
    state.voyages[0].confirmedPublished = true
    state.voyages[0].fields.granularity = .exact
    state.photos[0].coordinate = Coordinate(latitude: -30, longitude: 139)
    state.photos[0].capturedAt = "2026-01-01T00:00:00Z"
    state.photos[0].variant = .pending
    state.photos[1].capturedAt = "2026-01-02T00:00:00Z"
    state.photos[1].variant = .failed
    state.photos[1].source = nil
    state.photos[2].offlineCopy = OfflinePhotoCopy(revision: "7", variants: [:], byteCount: 0)
    let app = try await makeSettingsApp(state)
    let voyage = state.voyages[0]
    render(LocalVoyageView(id: voyage.id), app: app)
    render(LocalVoyageView(id: UUID()), app: app)
    render(PhotoImportView(voyage: voyage), app: app)
    render(ManagePhotosView(voyage: voyage), app: app)
    for photo in state.photos {
      render(OwnerPhotoInformation(photo: photo), app: app)
      render(
        OwnerGallery(voyageId: voyage.id, selectedId: photo.id, members: [photo.id]),
        app: app
      )
    }
    XCTAssertEqual(app.workspace?.photos, state.photos)
    XCTAssertTrue(app.workspace?.operations.isEmpty == true)
    XCTAssertNil(app.error)
  }

  func testRenderingReorderSelectionAndUndoDoesNotMutatePersistedOrder() async throws {
    let state = workspaceWithPhotos(remote: true)
    let app = try await makeSettingsApp(state)
    let voyage = state.voyages[0]
    let ids = state.photos.map(\.id)
    let management = PhotoManagement()
    management.reconcile(ids)
    management.reordering = true
    render(ManagePhotosView(voyage: voyage, management: management), app: app)
    management.reordering = false
    management.selecting = true
    management.arrangement.toggleSelection(ids[0])
    render(ManagePhotosView(voyage: voyage, management: management), app: app)
    XCTAssertTrue(app.workspace?.operations.isEmpty == true)
    management.arrangement.reset(ids)
    management.arrangement.toggleSelection(ids[0])
    await management.removeSelected(voyage, model: app)
    XCTAssertEqual(management.removed, [ids[0]])
    render(ManagePhotosView(voyage: voyage, management: management), app: app)
    let stored = try await app.store.read(accountId: voyage.ownerId)
    XCTAssertEqual(stored.photos(for: voyage.id).map(\.id), Array(ids.dropFirst()))
  }

  func testEditorRestoresLongFieldsAndArmedPublicationWithoutSubmitting() async throws {
    var state = workspaceWithPhotos(remote: true)
    var intent = try PublicationIntent.review(
      voyage: state.voyages[0],
      photos: state.photos,
      at: Date()
    )
    intent.serverId = UUID()
    intent.status = .processing
    state.publicationIntents = [intent]
    let app = try await makeSettingsApp(state)
    let voyage = state.voyages[0]
    let draft = VoyageDraft()
    draft.load(voyage, model: app)
    draft.fields.title = String(repeating: "a", count: 190)
    draft.fields.description = String(repeating: "b", count: 7_501)
    draft.fields.granularity = .exact
    render(VoyageEditor(voyage: voyage, draft: draft), app: app)
    render(VoyageEditor(), app: app)
    render(ManagePhotosView(voyage: voyage), app: app)
    render(LocalVoyageView(id: voyage.id), app: app)
    XCTAssertEqual(app.workspace?.publicationIntents.first?.id, intent.id)
    XCTAssertEqual(app.workspace?.voyages.first?.fields, voyage.fields)
    XCTAssertTrue(app.workspace?.operations.isEmpty == true)
  }

  func testMapCanRenderSelectedAndFittedPinsWithoutOpeningGallery() async throws {
    let app = try await makeSettingsApp(unlockedWorkspace())
    app.network = .wifi(constrained: false)
    let pin = MapPhotoPin(
      id: UUID(),
      coordinate: Coordinate(latitude: 12, longitude: 41, precisionM: 500)
    )
    var selected: [UUID] = []
    for id in [nil, pin.id] {
      render(VoyageMapView(pins: [pin], selectedPhotoId: id) { selected = $0 }, app: app)
    }
    XCTAssertTrue(selected.isEmpty)
  }
}

extension VoyageRenderingTests {
  func testGalleryActionsDeliverSelectedPhotoBeforeDismissing() {
    let ids = [UUID(), UUID(), UUID()]
    let navigation = GalleryNavigation(ids: ids, selectedId: UUID())
    XCTAssertEqual(navigation.selectedId, ids.first)
    navigation.next()
    XCTAssertEqual(navigation.selectedId, ids[1])
    navigation.previous()
    XCTAssertEqual(navigation.selectedId, ids[0])
    navigation.thumbnailAction(ids[2])()
    XCTAssertEqual(navigation.selectedId, ids[2])
    navigation.showInformation()
    XCTAssertTrue(navigation.showingInformation)
    var received: UUID?
    var dismissed = false
    let showOnMap = navigation.informationAction(ids[2]) { id in
      XCTAssertFalse(navigation.showingInformation)
      received = id
    } dismiss: {
      XCTAssertEqual(received, ids[2])
      dismissed = true
    }
    XCTAssertNil(received)
    showOnMap()
    XCTAssertTrue(dismissed)
  }
}

extension VoyageRenderingTests {
  func testMapOpensOnlyTheTappedClusterAndFitsExactCoordinates() async throws {
    let first = MapPhotoPin(id: UUID(), coordinate: Coordinate(latitude: 32, longitude: 42))
    let second = MapPhotoPin(id: UUID(), coordinate: first.coordinate)
    let other = MapPhotoPin(
      id: UUID(),
      coordinate: Coordinate(latitude: 30, longitude: 50, precisionM: 1_000)
    )
    var opened: [UUID] = []
    let map = VoyageMapView(pins: [first, second, other], selectedPhotoId: second.id) {
      opened = $0
    }
    let clusters = MapGeometry.cluster(map.pins, zoom: 10)
    let combined = try XCTUnwrap(clusters.first { $0.members.contains(first.id) })
    let isolated = try XCTUnwrap(clusters.first { $0.members.contains(other.id) })
    XCTAssertTrue(map.isSelected(combined))
    XCTAssertFalse(map.isSelected(isolated))
    _ = map.annotation(for: isolated)
    _ = map.annotation(for: combined)
    let app = try await makeSettingsApp(unlockedWorkspace())
    app.network = .wifi(constrained: false)
    let window = try hostFeature(map, app: app, router: SceneRouter())
    defer { window.isHidden = true; window.rootViewController = nil }
    window.layoutIfNeeded()
    await Task.yield()
    XCTAssertTrue(opened.isEmpty)
    map.open(combined)()
    XCTAssertEqual(opened, [first.id, second.id])
    map.open(isolated)()
    XCTAssertEqual(opened, [other.id])
    let exact = VoyageMapView(pins: [first]) { _ in XCTFail("Unexpected selection") }
    XCTAssertFalse(exact.isSelected(combined))
    let fitted = try XCTUnwrap(exact.fittedRegion)
    XCTAssertEqual(fitted.span.latitudeDelta, 0.01, accuracy: 0.0001)
  }
}

extension VoyageRenderingTests {
  func testAccessLossClearsPhotoListsWithoutMutatingTheStoredVoyage() async throws {
    let state = workspaceWithPhotos(remote: true)
    let app = try await makeSettingsApp(state)
    let voyage = state.voyages[0]
    let management = PhotoManagement()
    let actions = PhotoManagementActions(management: management, voyage: voyage, model: app)
    XCTAssertEqual(actions.photos.count, 3)
    app.workspace = nil
    app.activeAccountId = nil
    render(ManagePhotosView(voyage: voyage, management: management), app: app)
    render(PhotoImportView(voyage: voyage), app: app)
    render(OwnerGallery(voyageId: voyage.id, selectedId: state.photos[0].id), app: app)
    XCTAssertTrue(actions.photos.isEmpty)
    let saved = try await app.store.read(accountId: voyage.ownerId)
    XCTAssertEqual(saved.photos(for: voyage.id), state.photos)
  }

  func testConnectedReviewAndDownloadOptionsNeverSubmitWithoutAButtonPress() async throws {
    let state = workspaceWithPhotos(remote: true)
    let voyage = state.voyages[0]
    let app = try await makeSettingsApp(state)
    app.network = .wifi(constrained: false)
    render(LocalVoyageView(id: voyage.id), app: app)
    render(PublicationReview(voyageId: voyage.id, accepted: true), app: app)
    XCTAssertTrue(app.downloadingVoyages.isEmpty)
    XCTAssertTrue(app.workspace?.publicationIntents.isEmpty == true)
    XCTAssertTrue(app.workspace?.operations.isEmpty == true)
  }
}

extension VoyageRenderingTests {
  func testLockedAccountKeepsTheRemovalErrorVisibleAndPreservesPhotos() async throws {
    let state = workspaceWithPhotos(remote: true)
    let app = try await makeSettingsApp(state)
    let voyage = state.voyages[0]
    let management = PhotoManagement()
    management.reconcile(state.photos.map(\.id))
    management.arrangement.toggleSelection(state.photos[0].id)
    try await app.repository.lock(accountId: voyage.ownerId)
    await management.removeSelected(voyage, model: app)
    XCTAssertNotNil(management.error)
    render(ManagePhotosView(voyage: voyage, management: management), app: app)
    XCTAssertTrue(management.removed.isEmpty)
    let original = state.photos[0]
    XCTAssertNil(original.coordinate)
    render(OwnerPhotoInformation(photo: original), app: app)
    let actions = VoyageOwnerActions()
    XCTAssertTrue(actions.canRefresh(phase: .active, testing: false))
    XCTAssertFalse(actions.canRefresh(phase: .background, testing: false))
    XCTAssertFalse(actions.canRefresh(phase: .active, testing: true))
  }
}
