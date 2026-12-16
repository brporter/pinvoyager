import PinVoyagerData
import PinVoyagerDomain
import SwiftUI
import XCTest

@testable import PinVoyager

@MainActor
private final class DisconnectingVoyageTransport: HTTPTransport {
  weak var app: AppModel?
  let reply: HTTPResponse

  init(_ reply: HTTPResponse) { self.reply = reply }

  func send(_ request: URLRequest) async throws -> HTTPResponse {
    app?.network = .offline
    return reply
  }
}

@MainActor
final class RemoteVoyageViewTests: XCTestCase {
  private func reply(_ name: String = "voyage_detail") throws -> HTTPResponse {
    let bytes = try Data(
      contentsOf: Fixtures.directory("api").appendingPathComponent("\(name).json")
    )
    return HTTPResponse(status: 200, body: bytes)
  }

  func testRefreshPreservesClusterAndDismissalHandsOffPhotoReport() async throws {
    let data = try reply()
    let voyage = try APIJSON.decoder().decode(RemoteVoyage.self, from: data.body)
    let app = try await makeSettingsApp(
      unlockedWorkspace(),
      replies: [data, data, response(503, "{}"), data]
    )
    let content = RemoteVoyagePresentation()
    let refresh = content.refreshAction(id: voyage.id, model: app)
    let offlineAccess = app.publicAccess
    await refresh()
    XCTAssertNil(content.voyage)
    app.network = .wifi(constrained: false)
    await refresh()
    XCTAssertEqual(content.voyage?.id, voyage.id)
    XCTAssertEqual(content.navigationTitle(for: app.publicAccess), voyage.title)
    XCTAssertEqual(content.navigationTitle(for: offlineAccess), "Voyage")
    XCTAssertEqual(content.mode, "Map")
    let placed = voyage.photos.filter { $0.placed }.map(\.id)
    let id = try XCTUnwrap(placed.first)
    content.openCluster(Set(placed), in: voyage)
    let gallery = try XCTUnwrap(content.gallery)
    XCTAssertEqual(gallery.photos.map(\.id), placed)
    XCTAssertEqual(gallery.selectedId, id)
    content.mode = "Photos"
    await content.load(id: voyage.id, model: app)
    XCTAssertEqual(content.gallery?.id, gallery.id)
    XCTAssertEqual(content.gallery?.photos.map(\.id), placed)
    XCTAssertEqual(content.mode, "Photos")
    content.showOnMap(id)
    XCTAssertEqual(content.mode, "Map")
    XCTAssertEqual(content.selectedMapPhoto, id)
    XCTAssertEqual(content.galleryDismissed(), id)
    XCTAssertFalse(content.reporting)
    content.open(id, in: voyage)
    XCTAssertEqual(content.gallery?.photos.count, voyage.photos.count)
    content.reportPhoto(id)
    XCTAssertFalse(content.reporting)
    XCTAssertEqual(content.galleryDismissed(), id)
    XCTAssertTrue(content.reporting)
    XCTAssertEqual(content.reportingPhoto, id)
    content.reporting = false
    content.reportVoyage()
    XCTAssertTrue(content.reporting)
    XCTAssertNil(content.reportingPhoto)
    content.invalidate()
    XCTAssertNil(content.gallery)
    XCTAssertEqual(content.navigationTitle(for: app.publicAccess), "Voyage")
    await refresh()
    XCTAssertNil(content.voyage)
    XCTAssertNotNil(content.error)
    await content.load(id: voyage.id, model: app)
    XCTAssertNil(content.error)
    XCTAssertEqual(content.voyage?.id, voyage.id)
  }

  func testAccessChangeDiscardsBothLateDetailsAndLateErrors() async throws {
    for response in [try reply(), response(503, "{}")] {
      let transport = DisconnectingVoyageTransport(response)
      let credentials = TestCredentials()
      let app = AppModel(
        store: try CoreDataWorkspaceStore(url: nil),
        client: APIClient(origin: try testOrigin(), transport: transport, credentials: credentials),
        credentials: credentials
      )
      let content = RemoteVoyagePresentation()
      transport.app = app
      await content.load(id: UUID(), model: app)
      XCTAssertTrue(app.offline)
      XCTAssertNil(content.loadedAccess)
      XCTAssertNil(content.voyage)
      XCTAssertNil(content.error)
    }
  }

  func testGuestRedirectAndAuthenticatedBlocking() async throws {
    let app = try await makeSettingsApp(unlockedWorkspace())
    let router = SceneRouter()
    let traveler = UUID()
    await app.blockTraveler(traveler, router: router)
    XCTAssertTrue(app.publicAccess.blocked.contains(traveler))
    XCTAssertTrue(app.publicAccess.pendingBlocks)
    XCTAssertFalse(router.showingSignIn)
    app.activeAccountId = nil
    await app.blockTraveler(UUID(), router: router)
    XCTAssertTrue(router.showingSignIn)
    XCTAssertEqual(app.workspace?.operations.count, 1)
  }

  func testProfileTaskInvalidatesVisibleVoyagesOnAccessLoss() async throws {
    let app = try await makeSettingsApp(unlockedWorkspace(), replies: [reply("public_profile")])
    app.network = .wifi(constrained: false)
    let profile = ProfilePresentation(identifier: "fixture-owner", client: app.client)
    let window = try hostFeature(
      ProfileView(identifier: "fixture-owner", presentation: profile),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await awaitFeature { profile.profile != nil }
    XCTAssertEqual(profile.voyages.count, 1)
    XCTAssertEqual(profile.loadedAccess, app.publicAccess)
    app.network = .offline
    try await awaitFeature { profile.error != nil }
    XCTAssertTrue(profile.voyages.isEmpty)
    XCTAssertNil(profile.profile)
  }

  func testMountedVoyageLoadsMapAndClearsWhenOffline() async throws {
    let data = try reply()
    let voyage = try APIJSON.decoder().decode(RemoteVoyage.self, from: data.body)
    let app = try await makeSettingsApp(unlockedWorkspace(), replies: [data])
    app.network = .wifi(constrained: false)
    let content = RemoteVoyagePresentation()
    let window = try hostFeature(
      RemoteVoyageView(id: voyage.id, presentation: content).environment(\.scenePhase, .active),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await awaitFeature { content.voyage != nil }
    XCTAssertEqual(content.mode, "Map")
    XCTAssertEqual(content.loadedAccess, app.publicAccess)
    app.network = .offline
    try await awaitFeature { content.voyage == nil }
    XCTAssertNil(content.error)
  }

  func testPhotoInformationWithAndWithoutLocation() async throws {
    let voyage = try APIJSON.decoder().decode(RemoteVoyage.self, from: reply().body)
    let app = try await makeSettingsApp(unlockedWorkspace())
    for photo in voyage.photos {
      let window = try hostFeature(
        RemotePhotoInformation(photo: photo),
        app: app,
        router: SceneRouter()
      )
      defer { window.isHidden = true }
      let view = try XCTUnwrap(window.rootViewController?.view)
      XCTAssertGreaterThan(view.bounds.width, 0)
    }
  }
}

extension RemoteVoyageViewTests {
  private func imageReply(width: Int) -> HTTPResponse {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let size = CGSize(width: width, height: 16)
    let png = UIGraphicsImageRenderer(size: size, format: format).pngData { drawing in
      UIColor.systemTeal.setFill()
      drawing.fill(CGRect(origin: .zero, size: size))
    }
    return HTTPResponse(status: 200, body: png)
  }

  private func guestApp(_ transport: StubHTTP) throws -> AppModel {
    let credentials = TestCredentials()
    return AppModel(
      store: try CoreDataWorkspaceStore(url: nil),
      client: APIClient(origin: try testOrigin(), transport: transport, credentials: credentials),
      credentials: credentials
    )
  }

  private func photoScroll(in root: UIView) -> UIScrollView? {
    if let scroll = root as? UIScrollView, scroll.delegate is ZoomablePhoto.Coordinator {
      return scroll
    }
    for child in root.subviews {
      if let found = photoScroll(in: child) { return found }
    }
    return nil
  }

  func testGalleryRequestsFullResolutionOnlyOnZoomAndHidesItOffline() async throws {
    let transport = StubHTTP([imageReply(width: 24), imageReply(width: 48)])
    let app = try guestApp(transport)
    let base = "/api/photos/\(UUID())"
    let window = try hostFeature(
      GalleryImage(displayPath: base + "/display", fullPath: base + "/full"),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await awaitFeature { self.photoScroll(in: window) != nil }
    let scroll = try XCTUnwrap(photoScroll(in: window))
    let coordinator = try XCTUnwrap(scroll.delegate as? ZoomablePhoto.Coordinator)
    XCTAssertEqual(coordinator.imageView?.image?.cgImage?.width, 24)
    let initial = await transport.requests
    XCTAssertEqual(initial.compactMap { $0.url?.path }, [base + "/display"])
    scroll.layoutIfNeeded()
    scroll.setZoomScale(2, animated: false)
    coordinator.scrollViewDidZoom(scroll)
    try await awaitFeature { coordinator.imageView?.image?.cgImage?.width == 48 }
    coordinator.scrollViewDidZoom(scroll)
    let requests = await transport.requests
    XCTAssertEqual(requests.compactMap { $0.url?.path }, [base + "/display", base + "/full"])
    app.network = .offline
    try await awaitFeature { self.photoScroll(in: window) == nil }
    XCTAssertNil(app.error)
  }

  func testGalleryRecoversFromUnavailableOrCorruptPreviewWhenReopened() async throws {
    let base = "/api/photos/\(UUID())"
    for unavailable in [response(403, "{}"), response(200, "invalid")] {
      let transport = StubHTTP([unavailable, imageReply(width: 16)])
      let app = try guestApp(transport)
      let window = try hostFeature(
        GalleryImage(displayPath: base + "/display", fullPath: base + "/full"),
        app: app,
        router: SceneRouter()
      )
      defer { window.isHidden = true }
      try await awaitFeature { await transport.requests.count == 1 }
      XCTAssertNil(photoScroll(in: window))
      window.rootViewController = nil
      let reopened = try hostFeature(
        GalleryImage(displayPath: base + "/display", fullPath: base + "/full"),
        app: app,
        router: SceneRouter()
      )
      defer { reopened.isHidden = true }
      try await awaitFeature { self.photoScroll(in: reopened) != nil }
      let requests = await transport.requests
      XCTAssertEqual(requests.compactMap { $0.url?.path }, [base + "/display", base + "/display"])
    }
  }

  func testRemoteGalleryDisplaysSelectedPhotoAndCannotKeepItAfterAccessChanges() async throws {
    let voyage = try APIJSON.decoder().decode(RemoteVoyage.self, from: reply().body)
    let photo = try XCTUnwrap(voyage.photos.first { $0.coordinate != nil })
    let transport = StubHTTP(Array(repeating: imageReply(width: 24), count: 8))
    let app = try guestApp(transport)
    let selection = GallerySelection(photos: [photo], selectedId: photo.id)
    let gallery = RemoteGallery(selection: selection)
    let window = try hostFeature(gallery, app: app, router: SceneRouter())
    defer { window.isHidden = true }
    try await awaitFeature { self.photoScroll(in: window) != nil }
    let scroll = try XCTUnwrap(photoScroll(in: window))
    scroll.layoutIfNeeded()
    scroll.setZoomScale(2, animated: false)
    scroll.delegate?.scrollViewDidZoom?(scroll)
    try await awaitFeature { await transport.requests.contains { $0.url?.path == photo.fullUrl } }
    let requests = await transport.requests
    XCTAssertTrue(requests.contains { $0.url?.path == photo.displayUrl })
    XCTAssertTrue(
      requests.allSatisfy { $0.url?.path.contains(photo.id.uuidString.lowercased()) == true }
    )
    app.network = .offline
    try await awaitFeature { self.photoScroll(in: window) == nil }
  }

  func testBlockedTravelerDetailsNeverRequestPhotographs() async throws {
    let data = try reply()
    let voyage = try APIJSON.decoder().decode(RemoteVoyage.self, from: data.body)
    let transport = StubHTTP([data])
    let app = try guestApp(transport)
    var state = unlockedWorkspace()
    state.blockedAccounts = [voyage.ownerId]
    app.workspace = state
    let content = RemoteVoyagePresentation()
    let window = try hostFeature(
      RemoteVoyageView(id: voyage.id, presentation: content).environment(\.scenePhase, .active),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await awaitFeature { content.voyage != nil }
    window.layoutIfNeeded()
    let requests = await transport.requests
    XCTAssertEqual(requests.count, 1)
    XCTAssertTrue(app.publicAccess.blocked.contains(voyage.ownerId))
    XCTAssertNil(content.gallery)
  }
}

extension RemoteVoyageViewTests {
  func testVoyageHandsPhotoReportToSheetAfterGalleryDismisses() async throws {
    let data = try reply()
    let voyage = try APIJSON.decoder().decode(RemoteVoyage.self, from: data.body)
    let photo = try XCTUnwrap(voyage.photos.first)
    let transport = StubHTTP([data] + Array(repeating: imageReply(width: 24), count: 12))
    let app = try guestApp(transport)
    let content = RemoteVoyagePresentation()
    let window = try hostFeature(
      RemoteVoyageView(id: voyage.id, presentation: content).environment(\.scenePhase, .active),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    let root = try XCTUnwrap(window.rootViewController)
    try await awaitFeature { content.voyage != nil }
    content.openCluster([photo.id], in: voyage)
    try await awaitFeature {
      guard let gallery = root.presentedViewController, !gallery.isBeingPresented else {
        return false
      }
      return self.photoScroll(in: gallery.view) != nil
    }
    let gallery = try XCTUnwrap(root.presentedViewController)
    content.reportPhoto(photo.id)
    XCTAssertFalse(content.reporting)
    content.gallery = nil
    try await awaitFeature {
      guard let sheet = root.presentedViewController else { return false }
      return sheet !== gallery && !sheet.isBeingPresented && content.reporting
    }
    XCTAssertEqual(content.reportingPhoto, photo.id)
    XCTAssertFalse(content.reportAfterGallery)
    XCTAssertNil(content.gallery)
    content.reporting = false
    try await awaitFeature { root.presentedViewController == nil }
  }

  private func voyageReply(photoStatus: String?) throws -> HTTPResponse {
    let bytes = try reply().body
    var body = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    var photo = try XCTUnwrap((body["photos"] as? [[String: Any]])?.first)
    let photos: [[String: Any]]
    if let photoStatus {
      photo["variant_status"] = photoStatus
      photos = [photo]
    } else {
      photos = []
    }
    body["photos"] = photos
    body["photo_count"] = photos.count
    body["unplaced_count"] = photos.count
    body["placed_count"] = 0
    body["place_count"] = 0
    return HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: body))
  }

  func testFailedPhotoVariantsDoNotRequestUnavailableThumbnails() async throws {
    let data = try voyageReply(photoStatus: "failed")
    let voyage = try APIJSON.decoder().decode(RemoteVoyage.self, from: data.body)
    let transport = StubHTTP([data])
    let app = try guestApp(transport)
    let content = RemoteVoyagePresentation()
    let window = try hostFeature(
      RemoteVoyageView(id: voyage.id, presentation: content).environment(\.scenePhase, .active),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await awaitFeature { content.voyage != nil }
    XCTAssertEqual(content.mode, "Photos")
    XCTAssertEqual(content.voyage?.photos.first?.variantStatus, .failed)
    window.layoutIfNeeded()
    let requests = await transport.requests
    XCTAssertEqual(requests.count, 1)
    XCTAssertNil(content.error)
  }

  func testRetryAfterDeniedVoyageDoesNotReusePreviousResult() async throws {
    let data = try reply()
    let voyage = try APIJSON.decoder().decode(RemoteVoyage.self, from: data.body)
    let app = try await makeSettingsApp(unlockedWorkspace(), replies: [response(404, "{}"), data])
    app.network = .wifi(constrained: false)
    let content = RemoteVoyagePresentation()
    let buttons = FeatureButtons()
    let window = try hostFeature(
      RemoteVoyageView(id: voyage.id, presentation: content).environment(\.scenePhase, .active)
        .buttonStyle(FeatureButtons.Style(buttons: buttons)),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await awaitFeature { content.error != nil }
    XCTAssertNil(content.voyage)
    XCTAssertNil(content.loadedAccess)
    try await buttons.pressLast()
    try await awaitFeature { content.voyage != nil }
    XCTAssertEqual(content.voyage?.id, voyage.id)
    XCTAssertEqual(content.loadedAccess, app.publicAccess)
    XCTAssertNil(content.error)
  }

  func testEmptyOwnProfileAndBlockedTravelerDoNotLoadCoverPhotos() async throws {
    for blocked in [false, true] {
      let data = try reply("public_profile")
      let page = try APIJSON.decoder().decode(PublicProfile.self, from: data.body)
      let transport = StubHTTP([
        blocked ? data : response(200, "{\"user\":{\"id\":\"\(page.user.id)\"},\"voyages\":[]}")
      ])
      let app = try guestApp(transport)
      var state = unlockedWorkspace()
      if blocked {
        state.blockedAccounts = [page.user.id]
      } else {
        state = Workspace(account: LocalAccount(profile: page.user))
        app.activeAccountId = page.user.id
        try await app.credentials.save(SessionCredential(accountId: page.user.id, token: "fixture"))
      }
      app.workspace = state
      let profile = ProfilePresentation(identifier: "fixture-owner", client: app.client)
      let window = try hostFeature(
        ProfileView(identifier: "fixture-owner", presentation: profile),
        app: app,
        router: SceneRouter()
      )
      defer { window.isHidden = true }
      try await awaitFeature { profile.profile != nil }
      XCTAssertEqual(profile.loadedAccess, app.publicAccess)
      XCTAssertEqual(profile.voyages.isEmpty, !blocked)
      XCTAssertEqual(app.publicAccess.blocked.contains(page.user.id), blocked)
      let requests = await transport.requests
      XCTAssertEqual(requests.count, 1)
    }
  }
}

extension RemoteVoyageViewTests {
  func testReportSubjectsNeverChangeTheServerTarget() throws {
    let voyage = try APIJSON.decoder().decode(RemoteVoyage.self, from: reply().body)
    let photo = try XCTUnwrap(voyage.photos.first)
    let selection = GallerySelection(photos: [photo], selectedId: photo.id)
    XCTAssertEqual(selection.photo(photo.id)?.id, photo.id)
    XCTAssertNil(selection.photo(voyage.id))
    let traveler = UserProfile(id: voyage.ownerId, displayName: "Display name")
    let userReport = ReportView(traveler: traveler)
    XCTAssertEqual(userReport.target, "user:\(traveler.id)")
    XCTAssertEqual(userReport.subject, "Display name")
    XCTAssertEqual(ReportView(traveler: UserProfile(id: traveler.id)).subject, "Traveler")
    let voyageReport = ReportView(voyageId: voyage.id, title: voyage.title, photoId: nil)
    XCTAssertEqual(voyageReport.target, "voyage:\(voyage.id)")
    XCTAssertEqual(voyageReport.subject, voyage.title)
    let photoReport = ReportView(voyageId: voyage.id, title: voyage.title, photoId: photo.id)
    XCTAssertEqual(photoReport.target, "photo:\(photo.id)")
    XCTAssertEqual(photoReport.subject, "Photograph in \(voyage.title)")
    let removed = ReportView(voyageId: voyage.id, title: nil, photoId: photo.id)
    XCTAssertEqual(removed.target, photoReport.target)
    XCTAssertEqual(removed.subject, "Photograph in this voyage")
  }
}

extension RemoteVoyageViewTests {
  func testGalleryControlsUseSelectedMetadataAndOnlyExposeReportsToVisitors() throws {
    let voyage = try APIJSON.decoder().decode(RemoteVoyage.self, from: reply().body)
    let placed = try XCTUnwrap(voyage.photos.first { $0.placed })
    let unplaced = try XCTUnwrap(voyage.photos.first { !$0.placed })
    let content = RemoteVoyagePresentation()
    content.voyage = voyage
    content.open(placed.id, in: voyage)
    let selection = try XCTUnwrap(content.gallery)
    let owner = RemoteGallery(selection: selection, content: content, viewer: voyage.ownerId)
      .gallery(accountId: voyage.ownerId)
    XCTAssertNil(owner.report)
    XCTAssertEqual(owner.information(placed.id)?.photo.id, placed.id)
    XCTAssertNil(owner.information(UUID()))
    XCTAssertTrue(owner.canShowOnMap(placed.id))
    XCTAssertFalse(owner.canShowOnMap(unplaced.id))
    XCTAssertFalse(owner.canShowOnMap(UUID()))
    owner.showOnMap?(placed.id)
    XCTAssertEqual(content.mode, "Map")
    XCTAssertEqual(content.selectedMapPhoto, placed.id)
    let visitor = RemoteGallery(selection: selection, content: content, viewer: nil).gallery(
      accountId: nil
    )
    let report = try XCTUnwrap(visitor.report)
    report(unplaced.id)
    XCTAssertEqual(content.reportingPhoto, unplaced.id)
    XCTAssertFalse(content.reporting)
    XCTAssertEqual(content.galleryDismissed(), placed.id)
    XCTAssertTrue(content.reporting)
  }

  func testProfileRetryAfterFailureLoadsOnlyCurrentAccess() async throws {
    let data = try reply("public_profile")
    let app = try await makeSettingsApp(unlockedWorkspace(), replies: [response(503, "{}"), data])
    app.network = .wifi(constrained: false)
    let profile = ProfilePresentation(identifier: "fixture-owner", client: app.client)
    let buttons = FeatureButtons()
    let view = ProfileView(identifier: "fixture-owner", presentation: profile).buttonStyle(
      FeatureButtons.Style(buttons: buttons)
    )
    let window = try hostFeature(view, app: app, router: SceneRouter())
    defer { window.isHidden = true }
    try await awaitFeature { profile.error != nil }
    XCTAssertNil(profile.profile)
    try await buttons.pressLast()
    try await awaitFeature { profile.profile != nil }
    XCTAssertEqual(profile.loadedAccess, app.publicAccess)
    XCTAssertEqual(profile.voyages.count, 1)
    XCTAssertNil(profile.error)
  }

  func testPublicProfileLoadsAnotherPageFromItsCursor() async throws {
    let data = try reply("public_profile")
    let profilePage = try APIJSON.decoder().decode(PublicProfile.self, from: data.body)
    let first = response(
      200,
      "{\"user\":{\"id\":\"\(profilePage.user.id)\"},\"voyages\":[],\"next_before\":\"older\"}"
    )
    let app = try await makeSettingsApp(unlockedWorkspace(), replies: [first, data])
    app.network = .wifi(constrained: false)
    let profile = ProfilePresentation(identifier: "fixture-owner", client: app.client)
    let buttons = FeatureButtons()
    let view = ProfileView(identifier: "fixture-owner", presentation: profile).buttonStyle(
      FeatureButtons.Style(buttons: buttons)
    )
    let window = try hostFeature(view, app: app, router: SceneRouter())
    defer { window.isHidden = true }
    try await awaitFeature { profile.cursor != nil }
    XCTAssertTrue(profile.voyages.isEmpty)
    try await buttons.pressLast()
    try await awaitFeature { !profile.voyages.isEmpty }
    XCTAssertNil(profile.cursor)
    XCTAssertNil(profile.error)
    XCTAssertEqual(profile.voyages.map(\.id), profilePage.voyages.map(\.id))
  }
}

extension RemoteVoyageViewTests {
  func testRemoteMapAndGridOpenDifferentGallerySelections() throws {
    let voyage = try APIJSON.decoder().decode(RemoteVoyage.self, from: reply().body)
    let content = RemoteVoyagePresentation()
    content.voyage = voyage
    let placed = voyage.photos.filter { $0.coordinate != nil }.map(\.id)
    let selected = try XCTUnwrap(placed.first)
    content.selectedMapPhoto = selected
    let map = VoyageMapView(voyage: voyage, content: content)
    XCTAssertEqual(map.selectedPhotoId, selected)
    XCTAssertEqual(map.pins.map(\.id), placed)
    map.select([selected, selected])
    XCTAssertEqual(content.gallery?.photos.map(\.id), [selected])
    XCTAssertEqual(content.gallery?.members, [selected])
    let openPhoto = content.openPhotoAction(selected, in: voyage)
    openPhoto()
    XCTAssertEqual(content.gallery?.photos.map(\.id), voyage.photos.map(\.id))
    XCTAssertNil(content.gallery?.members)
    XCTAssertEqual(content.gallery?.selectedId, selected)
  }

  func testBlockActionRedirectsGuestWithoutChangingWorkspace() async throws {
    let app = try guestApp(StubHTTP([]))
    let router = SceneRouter()
    let block = app.blockTravelerAction(UUID(), router: router)
    block()
    try await awaitFeature { router.showingSignIn }
    XCTAssertTrue(app.publicAccess.blocked.isEmpty)
    XCTAssertNil(app.workspace)
  }
}

extension RemoteVoyageViewTests {
  func testForegroundPollingReplacesPendingPhotoWithFinalFailure() async throws {
    let pending = try voyageReply(photoStatus: "pending")
    let failed = try voyageReply(photoStatus: "failed")
    let voyage = try APIJSON.decoder().decode(RemoteVoyage.self, from: pending.body)
    let transport = StubHTTP([pending, failed])
    let app = try guestApp(transport)
    let content = RemoteVoyagePresentation()
    let window = try hostFeature(
      RemoteVoyageView(id: voyage.id, presentation: content)
        .environment(\.scenePhase, .active)
        .environment(\.dynamicTypeSize, .accessibility1),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await awaitFeature { content.voyage?.photos.first?.variantStatus == .pending }
    let first = try XCTUnwrap(content.voyage?.photos.first)
    try await awaitFeature { content.voyage?.photos.first?.variantStatus == .failed }
    XCTAssertEqual(content.voyage?.photos.first?.id, first.id)
    let requests = await transport.requests
    XCTAssertEqual(requests.count, 2)
    XCTAssertTrue(
      requests.allSatisfy {
        $0.url?.lastPathComponent.lowercased() == voyage.id.uuidString.lowercased()
      }
    )
    XCTAssertNil(content.error)
  }

  func testRefreshUsesCurrentAccessAndHidesTheTitleAfterADenial() async throws {
    let empty = try voyageReply(photoStatus: nil)
    let voyage = try APIJSON.decoder().decode(RemoteVoyage.self, from: empty.body)
    let transport = StubHTTP([empty, response(403, "{}")])
    let app = try guestApp(transport)
    let content = RemoteVoyagePresentation()
    let refresh = content.refreshAction(id: voyage.id, model: app)
    let window = try hostFeature(
      RemoteVoyageView(id: voyage.id, presentation: content).environment(\.scenePhase, .active),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await awaitFeature { content.voyage != nil }
    XCTAssertEqual(content.navigationTitle(for: app.publicAccess), voyage.title)
    XCTAssertEqual(content.voyage?.photos.count, 0)
    window.layoutIfNeeded()
    await refresh()
    XCTAssertNotNil(content.error)
    XCTAssertNil(content.voyage)
    XCTAssertEqual(content.navigationTitle(for: app.publicAccess), "Voyage")
    window.rootViewController = nil
    app.network = .offline
    await refresh()
    let requests = await transport.requests
    XCTAssertEqual(requests.count, 2)
  }

  func testOwnProfileNavigatesToMyVoyagesWithoutOpeningAReport() async throws {
    let owner = UserProfile(id: UUID(), displayName: "fixture-owner")
    let state = Workspace(account: LocalAccount(profile: owner))
    let page = response(200, "{\"user\":{\"id\":\"\(owner.id)\"},\"voyages\":[]}")
    let app = try await makeSettingsApp(state, replies: [page])
    app.network = .wifi(constrained: false)
    let buttons = FeatureButtons()
    let router = SceneRouter()
    router.selectedTab = .account
    let navigation = ProfileNavigation()
    let view = ProfileView(identifier: owner.id.uuidString, navigation: navigation)
      .buttonStyle(FeatureButtons.Style(buttons: buttons))
    let window = try hostFeature(view, app: app, router: router)
    defer { window.isHidden = true }
    try await buttons.pressLast()
    XCTAssertEqual(router.selectedTab, .voyages)
    XCTAssertFalse(navigation.reporting)
    XCTAssertNil(window.rootViewController?.presentedViewController)
    XCTAssertTrue(app.workspace?.operations.isEmpty == true)
  }

  func testGuestProfileReportPresentsBeforeSignInAndDoesNotSubmit() async throws {
    let user = UUID()
    let page = response(200, "{\"user\":{\"id\":\"\(user)\"},\"voyages\":[]}")
    let transport = StubHTTP([page])
    let app = try guestApp(transport)
    let router = SceneRouter()
    let identifier = user.uuidString
    let profile = ProfilePresentation(identifier: identifier, client: app.client)
    let navigation = ProfileNavigation()
    let window = try hostFeature(
      ProfileView(identifier: identifier, presentation: profile, navigation: navigation),
      app: app,
      router: router
    )
    defer { window.isHidden = true }
    let root = try XCTUnwrap(window.rootViewController)
    try await awaitFeature { profile.profile?.user.id == user }
    navigation.reportTraveler()
    try await awaitFeature { root.presentedViewController?.isBeingPresented == false }
    XCTAssertFalse(router.showingSignIn)
    router.signInAfterDismiss = true
    navigation.reporting = false
    try await awaitFeature { root.presentedViewController == nil && router.showingSignIn }
    XCTAssertFalse(router.signInAfterDismiss)
    let requests = await transport.requests
    XCTAssertEqual(requests.compactMap(\.httpMethod), ["GET"])
  }
}

extension RemoteVoyageViewTests {
  func testProfileRefreshAfterReconnectingStartsAtTheNewestPage() async throws {
    let user = UUID()
    let first = response(
      200,
      "{\"user\":{\"id\":\"\(user)\",\"display_name\":\"before\"},\"voyages\":[],\"next_before\":\"older\"}"
    )
    let latest = response(
      200,
      "{\"user\":{\"id\":\"\(user)\",\"display_name\":\"after\"},\"voyages\":[]}"
    )
    let transport = StubHTTP([first, latest])
    let app = try guestApp(transport)
    let profile = ProfilePresentation(identifier: user.uuidString, client: app.client)
    let window = try hostFeature(
      ProfileView(identifier: user.uuidString, presentation: profile),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await awaitFeature { profile.cursor == "older" }
    app.network = .offline
    try await awaitFeature { profile.error != nil && profile.profile == nil }
    app.network = .wifi(constrained: false)
    try await awaitFeature { profile.profile?.user.displayName == "after" }
    XCTAssertNil(profile.cursor)
    XCTAssertNil(profile.error)
    XCTAssertEqual(profile.loadedAccess, app.publicAccess)
    let requests = await transport.requests
    XCTAssertEqual(requests.count, 2)
    XCTAssertTrue(requests.allSatisfy { $0.url?.query == nil })
  }
}
