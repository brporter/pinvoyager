import MapKit
import PinVoyagerData
import PinVoyagerDomain
import SwiftUI
import XCTest

@testable import PinVoyager

@MainActor
func hostFeature<V: View>(_ view: V, app: AppModel, router: SceneRouter) throws -> UIWindow {
  let scene = try XCTUnwrap(
    UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
  )
  let window = UIWindow(windowScene: scene)
  let root = NavigationStack { view }
    .environment(app).environment(router).environment(WindowContext())
  window.rootViewController = UIHostingController(rootView: root)
  window.isHidden = false
  window.layoutIfNeeded()
  return window
}

@MainActor
func awaitFeature(
  file: StaticString = #filePath,
  line: UInt = #line,
  _ ready: () async -> Bool
) async throws {
  for _ in 0..<200 {
    if await ready() { return }
    try await Task.sleep(for: .milliseconds(20))
  }
  XCTFail("Expected feature state never appeared", file: file, line: line)
}

@MainActor
final class DiscoverViewTests: XCTestCase {
  private func mapReply(count: Int = 2) throws -> HTTPResponse {
    let bytes = try Data(
      contentsOf: Fixtures.directory("api").appendingPathComponent("discover_map.json")
    )
    let original = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    var cluster = try XCTUnwrap((original["clusters"] as? [[String: Any]])?.first)
    cluster["count"] = count
    var second = cluster
    second["photo_id"] = UUID().uuidString
    return HTTPResponse(
      status: 200,
      body: try JSONSerialization.data(withJSONObject: [
        "clusters": [cluster, second], "truncated": true,
      ])
    )
  }

  func testAntimeridianWorldBoundsAndDuplicateVoyageFiltering() async throws {
    let transport = try StubHTTP([mapReply(), mapReply()])
    let credentials = TestCredentials()
    let app = AppModel(
      store: try CoreDataWorkspaceStore(url: nil),
      client: APIClient(origin: try testOrigin(), transport: transport, credentials: credentials),
      credentials: credentials
    )
    let map = DiscoveryMapPresentation()
    for (width, west, east) in [(20.0, 165.0, -175.0), (360.0, -180.0, 180.0)] {
      map.cameraChanged(
        MKCoordinateRegion(
          center: CLLocationCoordinate2D(latitude: 85, longitude: 175),
          span: MKCoordinateSpan(latitudeDelta: 20, longitudeDelta: width)
        )
      )
      await map.query(model: app, width: 512)
      let requests = await transport.requests
      let url = try XCTUnwrap(requests.last?.url)
      let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
      let parameters = Dictionary(
        uniqueKeysWithValues: items.map { ($0.name, Double($0.value ?? "")) }
      )
      XCTAssertEqual(parameters["west"] ?? nil, west)
      XCTAssertEqual(parameters["east"] ?? nil, east)
      XCTAssertEqual(parameters["north"] ?? nil, 90)
      XCTAssertEqual(parameters["south"] ?? nil, 75)
      XCTAssertEqual(map.clusters.count, 2)
      XCTAssertEqual(map.visibleVoyages(for: app.publicAccess).count, 1)
      XCTAssertTrue(map.truncated)
    }
    app.network = .offline
    XCTAssertTrue(map.visibleVoyages(for: app.publicAccess).isEmpty)
    await map.query(model: app, width: 512)
    XCTAssertTrue(map.clusters.isEmpty)
    let requests = await transport.requests
    XCTAssertEqual(requests.count, 2)
  }

  func testClusterActivationZoomsUntilMaximumThenOffersVoyageSelection() async throws {
    let app = try await makeSettingsApp(
      unlockedWorkspace(),
      replies: [mapReply(), mapReply(count: 1)]
    )
    app.network = .wifi(constrained: false)
    let router = SceneRouter()
    let map = DiscoveryMapPresentation()
    await map.query(model: app, width: 512)
    let cluster = try XCTUnwrap(map.clusters.first)
    let initial = map.region.span.longitudeDelta
    map.activate(cluster, width: 512, router: router)
    XCTAssertEqual(map.position.region?.span.longitudeDelta, initial / 4)
    XCTAssertTrue(router.discoverPath.isEmpty)
    map.cameraChanged(
      MKCoordinateRegion(
        center: cluster.coordinate.mapCoordinate,
        span: MKCoordinateSpan(latitudeDelta: 0.0001, longitudeDelta: 0.0001)
      )
    )
    map.activate(cluster, width: 512, router: router)
    XCTAssertEqual(map.selectedCluster?.id, cluster.id)
    let selected = try XCTUnwrap(cluster.voyages.first)
    map.open(selected, router: router)
    XCTAssertNil(map.selectedCluster)
    XCTAssertEqual(router.discoverPath, [.voyage(selected.id)])
    await map.query(model: app, width: 512)
    let single = try XCTUnwrap(map.clusters.first)
    map.activate(single, width: 512, router: router)
    XCTAssertEqual(router.discoverPath.last, .voyage(single.voyageId))
  }

  func testOfflineAndPendingBlocksDeferRequestsAndRetryClearsErrors() async throws {
    var state = unlockedWorkspace()
    state.operations = [
      OutboxOperation(
        accountId: state.account.id,
        generation: 0,
        voyageId: nil,
        kind: .block(userId: UUID(), blocked: true)
      )
    ]
    let app = try await makeSettingsApp(state, replies: [response(503, "{}"), mapReply()])
    let map = DiscoveryMapPresentation()
    let router = SceneRouter()
    app.network = .wifi(constrained: false)
    let blocked = try hostFeature(DiscoveryMapView(active: false), app: app, router: router)
    defer { blocked.isHidden = true }
    await map.query(model: app, width: 512)
    XCTAssertNil(map.error)
    XCTAssertTrue(map.clusters.isEmpty)
    app.workspace?.operations = []
    await map.query(model: app, width: 512)
    XCTAssertNotNil(map.error)
    await map.query(model: app, width: 512)
    XCTAssertNil(map.error)
    XCTAssertFalse(map.clusters.isEmpty)
    app.network = .offline
    let offline = try hostFeature(DiscoveryMapView(), app: app, router: router)
    defer { offline.isHidden = true }
    XCTAssertFalse(router.showingSignIn)
  }

  func testHostedMapQueriesOnActivationAndClearsWhenOffline() async throws {
    let app = try await makeSettingsApp(
      unlockedWorkspace(),
      replies: [mapReply(), mapReply(), mapReply()]
    )
    app.network = .wifi(constrained: false)
    let map = DiscoveryMapPresentation()
    let router = SceneRouter()
    let window = try hostFeature(DiscoveryMapView(presentation: map), app: app, router: router)
    defer { window.isHidden = true }
    try await awaitFeature { !map.clusters.isEmpty }
    XCTAssertTrue(map.truncated)
    app.network = .offline
    try await awaitFeature { map.clusters.isEmpty }
    XCTAssertNil(map.selectedCluster)
  }
}
