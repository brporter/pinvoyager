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
    map.activation(for: cluster, width: 512, router: router)()
    XCTAssertEqual(map.position.region?.span.longitudeDelta, initial / 4)
    XCTAssertTrue(router.discoverPath.isEmpty)
    map.cameraChanged(
      MKCoordinateRegion(
        center: cluster.coordinate.mapCoordinate,
        span: MKCoordinateSpan(latitudeDelta: 0.0001, longitudeDelta: 0.0001)
      )
    )
    map.activation(for: cluster, width: 512, router: router)()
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
    map.selectedCluster = try XCTUnwrap(map.clusters.first)
    app.network = .offline
    try await awaitFeature { map.clusters.isEmpty }
    XCTAssertNil(map.selectedCluster)
  }
}

// Use SwiftUI's real button trigger in an isolated host. A test chooses a button
// by its role, or by its vertical position in a small, known fixture.
@MainActor
final class FeatureButtons {
  struct Entry {
    let center: CGFloat
    let role: ButtonRole?
    let press: @MainActor () -> Void
  }

  private var revision = 0
  fileprivate var entries: [UUID: Entry] = [:] {
    didSet { revision += 1 }
  }

  func visible(role: ButtonRole? = nil) -> [Entry] {
    entries.values.filter { $0.role == role }.sorted { $0.center < $1.center }
  }

  func pressLast(
    role: ButtonRole? = nil,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws {
    // Wait for the current set of rows to settle after asynchronous content changes.
    var previousRevision: Int?
    try await awaitFeature(file: file, line: line) {
      defer { previousRevision = self.revision }
      return self.revision == previousRevision && !self.visible(role: role).isEmpty
    }
    let button = try XCTUnwrap(visible(role: role).last, file: file, line: line)
    button.press()
  }

  struct Style: PrimitiveButtonStyle {
    let buttons: FeatureButtons

    func makeBody(configuration: Configuration) -> some View {
      Control(configuration: configuration, buttons: buttons)
    }

    private struct Control: View {
      let configuration: PrimitiveButtonStyleConfiguration
      let buttons: FeatureButtons
      @Environment(\.isEnabled)
      private var enabled
      @State
      private var id = UUID()

      var body: some View {
        configuration.label.background {
          GeometryReader { proxy in
            let center = proxy.frame(in: .global).midY
            Color.clear
              .onChange(of: enabled ? center : nil, initial: true) { _, position in
                buttons.entries[id] = position.map {
                  Entry(center: $0, role: configuration.role, press: { configuration.trigger() })
                }
              }
              .onDisappear { buttons.entries[id] = nil }
          }
        }
      }
    }
  }
}

extension DiscoverViewTests {
  func testSelectingClusterPresentsItsVoyagesAndAllowsOpeningOne() async throws {
    let app = try await makeSettingsApp(
      unlockedWorkspace(),
      replies: Array(repeating: mapReply(), count: 8)
    )
    app.network = .wifi(constrained: false)
    let map = DiscoveryMapPresentation()
    let router = SceneRouter()
    let window = try hostFeature(DiscoveryMapView(presentation: map), app: app, router: router)
    defer { window.isHidden = true }
    let root = try XCTUnwrap(window.rootViewController)
    try await awaitFeature { !map.clusters.isEmpty }
    let cluster = try XCTUnwrap(map.clusters.first)
    let voyage = try XCTUnwrap(cluster.voyages.first)
    map.selectedCluster = cluster
    try await awaitFeature { root.presentedViewController?.isBeingPresented == false }
    map.truncated = false
    map.retry()
    try await awaitFeature { map.truncated }
    XCTAssertEqual(map.selectedCluster?.voyages.first?.id, voyage.id)
    map.openAction(voyage, router: router)()
    try await awaitFeature { root.presentedViewController == nil }
    XCTAssertEqual(router.discoverPath, [.voyage(voyage.id)])
    XCTAssertNil(map.selectedCluster)
  }

  func testDiscoveryLoadsRecentVoyagesAndStartsMapOnlyWhenSelected() async throws {
    let page = try Data(
      contentsOf: Fixtures.directory("api").appendingPathComponent("voyage_list.json")
    )
    let transport = try StubHTTP(
      [HTTPResponse(status: 200, body: page)] + Array(repeating: mapReply(), count: 12)
    )
    let credentials = TestCredentials()
    let app = AppModel(
      store: try CoreDataWorkspaceStore(url: nil),
      client: APIClient(origin: try testOrigin(), transport: transport, credentials: credentials),
      credentials: credentials
    )
    let window = try hostFeature(DiscoverView(loadOnAppear: true), app: app, router: SceneRouter())
    defer { window.isHidden = true }
    try await awaitFeature { !app.discover.isEmpty }
    let owner = try XCTUnwrap(app.discover.first?.ownerId)
    let router = SceneRouter()
    router.createVoyage(in: app)()
    XCTAssertTrue(router.showingSignIn)
    XCTAssertEqual(router.pendingRoute, .createVoyage)
    router.cancelAuthentication()
    router.viewTraveler(owner)()
    XCTAssertEqual(router.discoverPath, [.profile(owner.uuidString)])
    let requests = await transport.requests
    XCTAssertFalse(requests.contains { $0.url?.path == "/api/map" })
    func segmented(in root: UIView) -> UISegmentedControl? {
      if let control = root as? UISegmentedControl { return control }
      for child in root.subviews {
        if let control = segmented(in: child) { return control }
      }
      return nil
    }
    let picker = try XCTUnwrap(segmented(in: window))
    XCTAssertEqual(picker.selectedSegmentIndex, 0)
    picker.selectedSegmentIndex = 1
    picker.sendActions(for: .valueChanged)
    try await awaitFeature { await transport.requests.contains { $0.url?.path == "/api/map" } }
    picker.selectedSegmentIndex = 0
    picker.sendActions(for: .valueChanged)
    XCTAssertNil(app.discoverError)
    XCTAssertFalse(app.discover.isEmpty)
  }

  func testHostedMapErrorCanBeRetriedWithoutLosingCamera() async throws {
    let app = try await makeSettingsApp(
      unlockedWorkspace(),
      replies: [response(503, "{}"), mapReply()]
    )
    app.network = .wifi(constrained: false)
    let map = DiscoveryMapPresentation()
    let window = try hostFeature(
      DiscoveryMapView(presentation: map),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await awaitFeature { map.error != nil }
    let longitude = map.region.center.longitude
    map.retry()
    try await awaitFeature { !map.clusters.isEmpty }
    XCTAssertNil(map.error)
    XCTAssertEqual(map.region.center.longitude, longitude, accuracy: 0.001)
  }
}

extension DiscoverViewTests {
  func testRecentVoyageRetryAndPaginationKeepTheSameAccount() async throws {
    let bytes = try Data(
      contentsOf: Fixtures.directory("api").appendingPathComponent("voyage_list.json")
    )
    let state = unlockedWorkspace()
    let app = try await makeSettingsApp(
      state,
      replies: [
        response(503, "{}"), response(200, #"{"voyages":[],"next_before":"older"}"#),
        HTTPResponse(status: 200, body: bytes),
      ]
    )
    app.network = .wifi(constrained: false)
    let buttons = FeatureButtons()
    let window = try hostFeature(
      DiscoverView(loadOnAppear: true).buttonStyle(FeatureButtons.Style(buttons: buttons)),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await awaitFeature { app.discoverError != nil }
    try await buttons.pressLast()
    try await awaitFeature { app.discoverCursor == "older" }
    XCTAssertTrue(app.discover.isEmpty)
    XCTAssertNil(app.discoverError)
    try await buttons.pressLast()
    try await awaitFeature { !app.discover.isEmpty }
    XCTAssertEqual(app.activeAccountId, state.account.id)
    XCTAssertNil(app.discoverError)
  }
}
