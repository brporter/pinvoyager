import PinVoyagerData
import PinVoyagerDomain
import SwiftUI
import XCTest

@testable import PinVoyager

@MainActor
final class VoyageLifecycleTests: XCTestCase {
  // These views already contain a NavigationStack and must be installed in a
  // window for SwiftUI to materialize lazy pages and invoke presentation hooks.
  private func present<V: View>(
    _ view: V,
    app: AppModel,
    router: SceneRouter = SceneRouter()
  ) throws -> UIWindow {
    let scene = try XCTUnwrap(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    )
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIHostingController(
      rootView: view.environment(app).environment(router).environment(WindowContext())
    )
    window.isHidden = false
    window.layoutIfNeeded()
    return window
  }

  private func presentedSheet(in controller: UIViewController?) -> UIViewController? {
    guard let controller else { return nil }
    if let sheet = controller.presentedViewController { return sheet }
    for child in controller.children {
      if let sheet = presentedSheet(in: child) { return sheet }
    }
    return nil
  }

  private func close(_ window: UIWindow) {
    window.rootViewController?.dismiss(animated: false)
    window.isHidden = true
    window.rootViewController = nil
  }

  func testPhotoInformationUsesSelectedPageAndDoesNotReportWithoutConsent() async throws {
    let state = workspaceWithPhotos()
    let app = try await makeSettingsApp(state)
    let id = state.photos[0].id
    let navigation = GalleryNavigation(ids: [id], selectedId: id)
    var visible: UUID?
    var details: UUID?
    var reported: UUID?
    let gallery = PhotoGallery(
      ids: [id],
      selectedId: id,
      navigation: navigation,
      report: { reported = $0 }
    ) { page, selected, _ in
      Color.blue.onAppear { if selected { visible = page } }
    } thumbnail: { _ in
      Color.green
    } information: { page in
      Text(page.uuidString).onAppear { details = page }
    }
    let window = try present(gallery, app: app)
    defer { close(window) }
    try await awaitFeature { visible == id }
    navigation.showInformation()
    try await awaitFeature { details == id }
    XCTAssertNil(reported)
    XCTAssertEqual(navigation.selectedId, id)
    XCTAssertNil(app.error)
  }

  func testOwnerGalleryKeepsClusterMembershipWhenAWebsitePhotoIsRemoved() async throws {
    var state = workspaceWithPhotos(remote: true)
    state.photos[0].source = nil
    state.photos[0].coordinate = Coordinate(latitude: 21.5, longitude: -73.2)
    state.photos[1].source = nil
    state.photos[1].offlineCopy = OfflinePhotoCopy(revision: "7", variants: [:], byteCount: 0)
    let app = try await makeSettingsApp(state)
    let ids = state.photos.prefix(2).map(\.id)
    let navigation = GalleryNavigation(ids: ids, selectedId: ids[0])
    var selectedMapPhoto: UUID?
    let gallery = OwnerGallery(
      voyageId: state.voyages[0].id,
      selectedId: ids[0],
      members: Set(ids),
      navigation: navigation,
      showOnMap: { selectedMapPhoto = $0 }
    )
    let window = try present(gallery, app: app)
    defer { close(window) }
    navigation.showInformation()
    try await awaitFeature { self.presentedSheet(in: window.rootViewController) != nil }
    XCTAssertNil(selectedMapPhoto)
    try await awaitFeature {
      self.presentedSheet(in: window.rootViewController)?.isBeingPresented == false
    }
    navigation.hideInformation()
    try await awaitFeature { self.presentedSheet(in: window.rootViewController) == nil }
    state.photos[0].deleted = true
    app.workspace = state
    try await awaitFeature { navigation.ids == [ids[1]] }
    XCTAssertEqual(navigation.selectedId, ids[1])
    XCTAssertFalse(navigation.zoomed)
    XCTAssertNil(selectedMapPhoto)
    XCTAssertNil(app.error)
  }

  func testLiveEditorRegistersNavigationSaveAndRestoresLatestWorkingCopy() async throws {
    var state = workspaceWithPhotos(remote: true)
    state.voyages[0].confirmedPublished = true
    let voyage = state.voyages[0]
    let app = try await makeSettingsApp(state)
    let router = SceneRouter()
    let draft = VoyageDraft()
    let window = try present(VoyageEditor(voyage: voyage, draft: draft), app: app, router: router)
    defer { close(window) }
    try await awaitFeature { router.beforeNavigation != nil }
    XCTAssertEqual(draft.fields, voyage.fields)
    draft.fields.title = "Later title"
    try await awaitFeature { app.workspace?.workingCopies.first?.fields.title == "Later title" }
    draft.fields.description = "Saved before the automatic delay"
    let save = try XCTUnwrap(router.beforeNavigation)
    try await save()
    let saved = try await app.store.read(accountId: voyage.ownerId)
    XCTAssertEqual(saved.workingCopies.first?.fields, draft.fields)
    XCTAssertEqual(saved.voyages.first?.fields, voyage.fields)
    XCTAssertTrue(saved.operations.isEmpty)
    window.rootViewController = nil
    try await awaitFeature { router.beforeNavigation == nil }
  }

  func testPrecisionPreviewDoesNotChangeTheVoyageOrPrivateLocation() async throws {
    var state = workspaceWithPhotos()
    let coordinate = Coordinate(latitude: 13, longitude: 59)
    state.photos[1].coordinate = coordinate
    let app = try await makeSettingsApp(state)
    let draft = VoyageDraft()
    let router = SceneRouter()
    let voyage = state.voyages[0]
    let window = try present(VoyageEditor(voyage: voyage, draft: draft), app: app, router: router)
    defer { close(window) }
    try await awaitFeature { router.beforeNavigation != nil }
    draft.showPrecision()
    try await awaitFeature { self.presentedSheet(in: window.rootViewController) != nil }
    XCTAssertEqual(draft.fields.granularity, voyage.fields.granularity)
    XCTAssertEqual(app.workspace?.photos[1].coordinate, coordinate)
    XCTAssertTrue(app.workspace?.operations.isEmpty == true)
  }

  func testFailedCreateRemainsEditableWhenRestored() async throws {
    let app = try await makeSettingsApp(unlockedWorkspace())
    let draft = VoyageDraft()
    draft.load(nil, model: app)
    let router = SceneRouter()
    let saved = await draft.save(app, router: router, workingCopyOnly: false)
    XCTAssertFalse(saved)
    let failure = try XCTUnwrap(draft.fieldError)
    let window = try present(VoyageEditor(draft: draft), app: app, router: router)
    defer { close(window) }
    try await awaitFeature { router.beforeNavigation != nil }
    XCTAssertEqual(draft.fieldError, failure)
    XCTAssertTrue(app.localVoyages.isEmpty)
    XCTAssertFalse(draft.saving)
  }

  func testPendingOwnerActionsAreConsumedOnlyByTheirTargetVoyage() async throws {
    let state = workspaceWithPhotos()
    let id = state.voyages[0].id
    for action in [OwnerAction.edit(id), .addPhotos(id)] {
      let app = try await makeSettingsApp(state)
      let router = SceneRouter()
      let window = try hostFeature(LocalVoyageView(id: id), app: app, router: router)
      defer { close(window) }
      let unrelated = OwnerAction.edit(UUID())
      router.ownerAction = unrelated
      window.layoutIfNeeded()
      await Task.yield()
      XCTAssertEqual(router.ownerAction, unrelated)
      router.ownerAction = action
      try await awaitFeature { router.ownerAction == nil }
      if case .edit = action {
        try await awaitFeature { router.beforeNavigation != nil }
      }
      XCTAssertNil(app.error)
      XCTAssertEqual(app.localVoyages.first?.id, id)
      XCTAssertTrue(app.workspace?.operations.isEmpty == true)
    }
  }
}

extension VoyageLifecycleTests {
  func testForegroundRefreshRequiresActiveSceneAndStopsWhenRemotePhotosAreReady() async throws {
    let directory = Fixtures.directory("api")
    let detail = try Data(contentsOf: directory.appendingPathComponent("voyage_detail.json"))
    let metadata = try Data(contentsOf: directory.appendingPathComponent("photo_list.json"))
    let remote = try APIJSON.decoder().decode(RemoteVoyage.self, from: detail)
    var state = Workspace(
      account: LocalAccount(profile: UserProfile(id: remote.ownerId, displayName: "alice"))
    )
    var voyage = LocalVoyage(ownerId: remote.ownerId, fields: remote.fields)
    voyage.serverId = remote.id
    state.voyages = [voyage]
    let app = try await makeSettingsApp(
      state,
      replies: [HTTPResponse(status: 200, body: detail), HTTPResponse(status: 200, body: metadata)]
    )
    let actions = VoyageOwnerActions()
    await actions.observe(voyage.id, model: app) { true }
    XCTAssertTrue(app.workspace?.photos.isEmpty == true)
    app.network = .wifi(constrained: false)
    await actions.observe(voyage.id, model: app) { false }
    XCTAssertTrue(app.workspace?.photos.isEmpty == true)
    var checks = 0
    await actions.observe(voyage.id, model: app) {
      checks += 1
      return checks == 1
    }
    XCTAssertEqual(checks, 1)
    XCTAssertEqual(app.workspace?.photos.count, remote.photos.count)
    XCTAssertNil(actions.pollingState(voyage.id, workspace: app.workspace))
    XCTAssertNil(app.error)
  }

  func testQueuedReviewKeepsExactLocationConsentAndDoesNotSubmitTwice() async throws {
    var state = workspaceWithPhotos(remote: true)
    state.voyages[0].fields.granularity = .exact
    let id = state.voyages[0].id
    let app = try await makeSettingsApp(state)
    let queued = await VoyageOwnerActions.queue(id, accepted: true, model: app)
    XCTAssertTrue(queued)
    let window = try present(PublicationReview(voyageId: id, queued: queued), app: app)
    defer { close(window) }
    await Task.yield()
    let saved = try await app.store.read(accountId: state.account.id)
    XCTAssertEqual(saved.publicationIntents.count, 1)
    XCTAssertEqual(saved.publicationIntents.first?.fields.granularity, .exact)
    XCTAssertEqual(saved.publicationIntents.first?.status, .queued)
    XCTAssertFalse(saved.voyages[0].confirmedPublished)
  }

  func testOwnerCanReviewWebsitePhotosWhileAnotherPhotoAwaitsUndo() async throws {
    var state = workspaceWithPhotos(remote: true)
    state.photos[0].source = nil
    state.photos[0].coordinate = Coordinate(latitude: -33, longitude: 147)
    let app = try await makeSettingsApp(state)
    let actions = VoyageOwnerActions()
    let id = state.voyages[0].id
    await actions.remove(state.photos[2], model: app)
    let galleryPhoto = state.photos[0]
    let window = try hostFeature(
      LocalVoyageView(id: id, actions: actions),
      app: app,
      router: SceneRouter()
    )
    defer { close(window) }
    actions.openCluster([galleryPhoto.id], photos: state.photos)
    try await awaitFeature { self.presentedSheet(in: window.rootViewController) != nil }
    XCTAssertEqual(actions.galleryPhoto?.id, galleryPhoto.id)
    XCTAssertEqual(actions.galleryMembers, [galleryPhoto.id])
    XCTAssertEqual(actions.lastRemovedPhoto, state.photos[2].id)
    XCTAssertTrue(app.workspace?.canUndoPhotoRemoval([state.photos[2].id]) == true)
    XCTAssertNil(app.error)
  }
}

extension VoyageLifecycleTests {
  private func photoScroll(in view: UIView) -> UIScrollView? {
    if let scroll = view as? UIScrollView, scroll.delegate is ZoomablePhoto.Coordinator {
      return scroll
    }
    for child in view.subviews {
      if let found = photoScroll(in: child) { return found }
    }
    return nil
  }

  func testZoomingStoredOriginalLocksPagingUntilScaleResets() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let vault = try FileVault(root: directory)
    let state = workspaceWithPhotos()
    let photo = state.photos[0]
    let bytes = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 60)).pngData { context in
      context.fill(CGRect(x: 0, y: 0, width: 80, height: 60))
    }
    let path = try XCTUnwrap(photo.source?.relativePath)
    try await vault.write(bytes, relativePath: path, accountId: state.account.id)
    let app = try await makeSettingsApp(state, vault: vault)
    let navigation = GalleryNavigation(ids: [photo.id], selectedId: photo.id)
    let gallery = OwnerGallery(
      voyageId: photo.voyageId,
      selectedId: photo.id,
      members: [photo.id],
      navigation: navigation
    )
    let window = try present(gallery, app: app)
    defer { close(window) }
    try await awaitFeature { self.photoScroll(in: window) != nil }
    let scroll = try XCTUnwrap(photoScroll(in: window))
    let coordinator = try XCTUnwrap(scroll.delegate as? ZoomablePhoto.Coordinator)
    XCTAssertNotNil(coordinator.imageView?.image)
    scroll.layoutIfNeeded()
    for scale in [CGFloat(2), CGFloat(1)] {
      scroll.setZoomScale(scale, animated: false)
      coordinator.scrollViewDidZoom(scroll)
      XCTAssertEqual(navigation.zoomed, scale > 1)
    }
    XCTAssertEqual(navigation.selectedId, photo.id)
    XCTAssertTrue(app.downloadingPhotos.isEmpty)
    XCTAssertNil(app.error)
  }
}

extension VoyageLifecycleTests {
  func testOwnerManagementRecoveryAndPublicationPresentWithoutMutatingTheVoyage() async throws {
    let state = workspaceWithPhotos(remote: true)
    let app = try await makeSettingsApp(state)
    let id = state.voyages[0].id
    let actions = VoyageOwnerActions()
    let window = try hostFeature(
      LocalVoyageView(id: id, actions: actions),
      app: app,
      router: SceneRouter()
    )
    defer { close(window) }
    actions.managePhotos()
    try await awaitFeature {
      self.presentedSheet(in: window.rootViewController)?.isBeingPresented == false
    }
    XCTAssertTrue(actions.managing)
    actions.managing = false
    try await awaitFeature { self.presentedSheet(in: window.rootViewController) == nil }
    actions.recover(state.photos[0])()
    try await awaitFeature {
      self.presentedSheet(in: window.rootViewController)?.isBeingPresented == false
    }
    XCTAssertEqual(actions.recovering?.id, state.photos[0].id)
    actions.recovering = nil
    try await awaitFeature { self.presentedSheet(in: window.rootViewController) == nil }
    actions.reviewPublication()
    try await awaitFeature {
      self.presentedSheet(in: window.rootViewController)?.isBeingPresented == false
    }
    XCTAssertTrue(actions.publication)
    XCTAssertTrue(app.workspace?.publicationIntents.isEmpty == true)
    XCTAssertTrue(app.workspace?.operations.isEmpty == true)
    XCTAssertEqual(app.workspace?.photos(for: id), state.photos)
  }

  func testManagerKeepsUncommittedMovesWhenNewPhotosArriveAndOpensImport() async throws {
    var state = workspaceWithPhotos(remote: true)
    let voyage = state.voyages[0]
    let incoming = state.photos.removeLast()
    let app = try await makeSettingsApp(state)
    let management = PhotoManagement()
    let window = try present(ManagePhotosView(voyage: voyage, management: management), app: app)
    defer { close(window) }
    try await awaitFeature { management.arrangement.ids == state.photos.map(\.id) }
    management.reorder()
    management.move(state.photos[1].id, by: -1)()
    state.photos.append(incoming)
    app.workspace = state
    try await awaitFeature { management.arrangement.ids.count == 3 }
    XCTAssertEqual(
      management.arrangement.ids,
      [state.photos[1].id, state.photos[0].id, incoming.id]
    )
    PhotoManagementActions(management: management, voyage: voyage, model: app).cancelOrder()
    management.addPhotos()
    try await awaitFeature { self.presentedSheet(in: window.rootViewController) != nil }
    XCTAssertEqual(management.arrangement.ids, state.photos.map(\.id))
    XCTAssertTrue(app.workspace?.operations.isEmpty == true)
  }

  func testOpeningCameraWithPermissionDeniedKeepsTheImportIntact() async throws {
    let state = workspaceWithPhotos()
    let app = try await makeSettingsApp(state)
    let camera = CameraController(permission: { _ in false })
    app.makeCamera = { camera }
    let batch = VoyagePhotoImport()
    let window = try present(PhotoImportView(voyage: state.voyages[0], batch: batch), app: app)
    defer { close(window) }
    batch.takePhoto()
    try await awaitFeature { camera.error != nil }
    XCTAssertEqual(camera.error, CameraError.permission.localizedDescription)
    XCTAssertNil(batch.presentation)
    XCTAssertEqual(app.workspace?.photos, state.photos)
  }

  func testStoppingDuringPreparationKeepsTheCurrentFailureVisibleForRecovery() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let state = workspaceWithPhotos()
    let app = try await makeSettingsApp(state, vault: FileVault(root: root))
    let batch = VoyagePhotoImport()
    let voyage = state.voyages[0]
    let gate = AsyncStream<Void>.makeStream()
    let source = PickerPhotoSource(filename: "unavailable.jpg") {
      for await _ in gate.stream { break }
      return nil
    }
    let task = Task { await batch.importSelection([source], voyage: voyage, model: app) }
    try await awaitFeature { batch.presentation?.progress.isEmpty == false }
    let window = try present(PhotoImportView(voyage: voyage, batch: batch), app: app)
    defer { close(window) }
    XCTAssertEqual(batch.presentation?.preparing, true)
    batch.stop()
    gate.continuation.finish()
    let accepted = await task.value
    XCTAssertTrue(accepted)
    try await awaitFeature { batch.presentation?.failures.count == 1 }
    window.layoutIfNeeded()
    XCTAssertEqual(batch.presentation?.preparing, false)
    XCTAssertEqual(app.workspace?.photos(for: voyage.id).last?.transfer, .needsSource)
    XCTAssertEqual(app.workspace?.photos(for: voyage.id).last?.filename, "unavailable.jpg")
  }
}
