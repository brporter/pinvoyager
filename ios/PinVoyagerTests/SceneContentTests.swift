import PinVoyagerDomain
import SwiftUI
import XCTest

@testable import PinVoyager

@MainActor
final class SceneContentTests: XCTestCase {
  @Observable
  final class SavedState {
    var account = ""
    var routes = Data()
    var restored = false
  }

  private func content(_ model: AppModel, saved: SavedState) -> SceneContent {
    @Bindable
    var saved = saved
    return SceneContent(
      model: model,
      router: SceneRouter(),
      window: WindowContext(),
      restored: $saved.restored,
      savedRoutes: $saved.routes,
      savedAccount: $saved.account
    )
  }

  func testRestorationWaitsForInitialReadAndClearsOnSignOut() async throws {
    var state = unlockedWorkspace()
    state.account.profile.displayName = "Explorer"
    let model = try await makeSettingsApp(state)
    let stored = SavedState()
    let view = content(model, saved: stored)
    let previous = SceneRouter()
    previous.selectedTab = .sync
    previous.pendingRoute = .createVoyage
    stored.routes = previous.restorationData(accountId: state.account.id)
    view.saveRoutes(stored.routes, Data())
    XCTAssertFalse(stored.routes.isEmpty)
    view.restore(testing: false)
    try await awaitFeature { view.router.showingCreation }
    XCTAssertTrue(stored.restored)
    XCTAssertEqual(view.router.selectedTab, .sync)
    view.accountChanged(nil, state.account.id)
    XCTAssertEqual(stored.account, state.account.id.uuidString)
    for tab in AppTab.allCases {
      view.select(tab)()
      _ = view.tabRow(tab)
      XCTAssertEqual(view.router.selectedTab, tab)
    }
    view.select(.discover)()
    view.restore(testing: true)
    XCTAssertEqual(view.router.selectedTab, .discover)
    view.open(model.webOrigin.url(path: ["settings"]))
    try await awaitFeature { view.router.selectedTab == .account }
    view.saveRoutes(stored.routes, Data())
    XCTAssertTrue(stored.routes.isEmpty)
    view.accountChanged(state.account.id, nil)
    XCTAssertTrue(stored.account.isEmpty)
    XCTAssertFalse(view.router.showingCreation)
  }

  func testAuthenticationAndErrorPresentation() async throws {
    let model = try await makeSettingsApp(unlockedWorkspace())
    let view = content(model, saved: SavedState())
    model.workspace?.account.profile.displayName = nil
    view.router.pendingRoute = .createVoyage
    view.signedIn()
    try await awaitFeature { view.router.showingNameSetup }
    _ = view.setupName()
    view.named()
    XCTAssertNil(view.router.pendingRoute)
    model.workspace?.account.profile.displayName = "Host"
    view.router.pendingRoute = .createVoyage
    view.named()
    try await awaitFeature { view.router.showingCreation }
    _ = view.editor()
    XCTAssertTrue(view.banner?.contains("Offline") == true)
    model.network = .cellular(constrained: false)
    model.workspace?.policy.wifiOnly = true
    XCTAssertEqual(view.banner, "Waiting for Wi-Fi")
    model.workspace?.account.access = .requiresSignIn
    XCTAssertEqual(view.banner, "Sign in to resume syncing")
    _ = view.signIn()
    view.router.pendingRoute = .createVoyage
    view.signedIn()
    XCTAssertNil(view.router.pendingRoute)
    model.error = "Missing"
    XCTAssertTrue(view.showingError.wrappedValue)
    view.showingError.wrappedValue = false
    XCTAssertNil(model.error)
    XCTAssertEqual(PhotoPlaceholder().label, "Photograph")
  }

  func testScenePhaseAndRetry() async throws {
    let bootstrap = AppBootstrap(makeStore: { _ in throw CocoaError(.fileReadCorruptFile) })
    var preparations = 0
    for phase in [ScenePhase.inactive, .active, .background] {
      bootstrap.transition(to: phase, testing: false) { preparations += 1 }
      bootstrap.transition(to: phase, testing: true) { preparations += 1 }
    }
    XCTAssertEqual(preparations, 1)
    StartupView(bootstrap: bootstrap).retry()
    try await awaitFeature { bootstrap.error != nil }
    XCTAssertNil(bootstrap.model)
  }
}

extension SceneContentTests {
  func testRouteEncodingFailureFallsBackToEmptyState() {
    XCTAssertTrue(SceneRouter.encode(Double.infinity).isEmpty)
  }

  func testPrecisionSelectionRequiresConfirmation() {
    var value = Granularity.exact
    var published: Granularity?
    var closed = false
    let options = PrecisionOptions(
      choice: Binding(get: { value }, set: { value = $0 }),
      coordinate: nil,
      confirm: { published = $0 },
      close: { closed = true }
    )
    for level in Granularity.allCases {
      options.select(level)()
      XCTAssertEqual(value, level)
      XCTAssertNil(published)
      XCTAssertFalse(closed)
    }
    options.select(.exact)()
    options.done()
    XCTAssertEqual(published, .exact)
    XCTAssertTrue(closed)
  }

  func testLocalListFilteringAndDraft() async throws {
    var state = workspaceWithPhotos()
    let voyage = state.voyages[0]
    state.scratch = voyage.fields
    let model = try await makeSettingsApp(state)
    let view = VoyageList(model: model, router: SceneRouter(), selection: VoyageListSelection())
    let window = try hostFeature(MyVoyagesView(), app: model, router: view.router)
    defer { window.isHidden = true }
    await view.refresh()
    XCTAssertEqual(view.status(voyage), "Saved on this iPhone")
    let create = OutboxOperation(
      accountId: state.account.id,
      generation: state.account.generation,
      voyageId: voyage.id,
      kind: .create(voyage.fields)
    )
    model.workspace?.operations.append(create)
    XCTAssertEqual(view.status(voyage), "Changes waiting to sync")
    model.workspace?.operations[0].state = .canceled
    XCTAssertEqual(view.status(voyage), "Saved on this iPhone")
    view.selection.search = "wInter"
    view.selection.filter = "Drafts"
    _ = view.visibilityOptions.content("Drafts")
    XCTAssertEqual(view.voyages.first?.id, voyage.id)
    view.selection.filter = "Public"
    XCTAssertTrue(view.voyages.isEmpty)
    view.selection.confirm(voyage)()
    XCTAssertTrue(view.confirmingDeletion.wrappedValue)
    XCTAssertEqual(view.deletionTitle, "Delete from this iPhone")
    XCTAssertTrue(view.deletionMessage.contains("3 unsynced"))
    view.confirmingDeletion.wrappedValue = false
    XCTAssertNil(view.deletion)
    view.continueDraft()
    XCTAssertTrue(view.router.showingCreation)
    view.router.showingCreation = false
    model.workspace = nil
    view.create()
    XCTAssertEqual(view.router.pendingRoute, .createVoyage)
    view.signIn()
    XCTAssertTrue(view.router.showingSignIn)
  }

  func testRemoteVoyageDeletionCanBeUndoneOffline() async throws {
    let state = workspaceWithPhotos(remote: true)
    let model = try await makeSettingsApp(state)
    let voyage = state.voyages[0]
    let view = VoyageList(model: model, router: SceneRouter(), selection: VoyageListSelection())
    view.selection.confirm(voyage)()
    XCTAssertTrue(view.deletionMessage.contains("Website deletion"))
    view.delete()
    XCTAssertNil(view.selection.deleting)
    try await awaitFeature { model.workspace?.canUndoVoyageDeletion(voyage.id) == true }
    view.undo(voyage.id, account: state.account.id)()
    try await awaitFeature { model.localVoyages.first?.id == voyage.id }
    XCTAssertFalse(model.workspace?.canUndoVoyageDeletion(voyage.id) == true)
  }
}
