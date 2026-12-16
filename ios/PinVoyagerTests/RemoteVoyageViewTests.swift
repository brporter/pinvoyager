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
    await content.load(id: voyage.id, model: app)
    XCTAssertNil(content.voyage)
    app.network = .wifi(constrained: false)
    await content.load(id: voyage.id, model: app)
    XCTAssertEqual(content.voyage?.id, voyage.id)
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
    await content.load(id: voyage.id, model: app)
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
