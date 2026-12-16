import PinVoyagerDomain
import SwiftUI

struct RootView: View {
  @Bindable
  var model: AppModel

  @State
  private var router = SceneRouter()

  @State
  private var window = WindowContext()

  @State
  private var restored = false

  @SceneStorage
  private var savedRoutes: Data

  @AppStorage
  private var savedAccount: String

  init(model: AppModel) {
    self.model = model
    _savedRoutes = SceneStorage(wrappedValue: Data(), "routes.v1")
    _savedAccount = AppStorage(wrappedValue: "", "activeAccountId")
  }

  var body: SceneContent {
    SceneContent(
      model: model,
      router: router,
      window: window,
      restored: $restored,
      savedRoutes: $savedRoutes,
      savedAccount: $savedAccount
    )
  }
}

struct SceneContent: View {
  let model: AppModel
  @Bindable
  var router: SceneRouter
  let window: WindowContext
  @Binding
  var restored: Bool
  @Binding
  var savedRoutes: Data
  @Binding
  var savedAccount: String
  @Environment(\.horizontalSizeClass)
  private var sizeClass

  var body: some View {
    VStack(spacing: 0) {
      connectionBanner
      Group {
        if sizeClass == .regular {
          NavigationSplitView {
            List(AppTab.allCases, id: \.self, rowContent: tabRow)
              .navigationTitle("PinVoyager")
          } detail: {
            destination(router.selectedTab)
          }
        } else {
          TabView(selection: $router.selectedTab) {
            ForEach(AppTab.allCases, id: \.self) { tab in
              Tab(tab.title, systemImage: tab.symbol, value: tab) {
                destination(tab)
              }.badge(tab == .sync ? model.workspace?.attentionCount ?? 0 : 0)
            }
          }
        }
      }
    }
    .sheet(isPresented: $router.showingSignIn, onDismiss: signedIn, content: signIn)
    .sheet(isPresented: $router.showingNameSetup, onDismiss: named, content: setupName)
    .sheet(
      isPresented: $router.showingCreation,
      onDismiss: router.creationDismissed,
      content: editor
    )
    .alert(
      "Could not complete this action",
      isPresented: showingError
    ) {
      Button("OK", action: clearError)
    } message: {
      Text(model.error ?? "")
    }
    .onChange(of: router.restorationData(accountId: model.activeAccountId), saveRoutes)
    .onChange(of: model.activeAccountId, accountChanged)
    .onAppear { restore(testing: AppBootstrap.isUITesting) }
    .onOpenURL(perform: open)
    .task { if !AppBootstrap.isUITesting { await model.activate() } }
    .environment(model)
    .environment(router)
    .environment(window)
    .background(WindowAccessor(context: window).frame(width: 0, height: 0))
  }

  func tabRow(_ tab: AppTab) -> some View {
    Button(action: select(tab)) {
      Label(tab.title, systemImage: tab.symbol)
    }
    .listRowBackground(router.selectedTab == tab ? Color.accentColor.opacity(0.12) : .clear)
  }

  func select(_ tab: AppTab) -> () -> Void { { router.selectedTab = tab } }

  func signIn() -> SignInView { SignInView() }
  func editor() -> VoyageEditor { VoyageEditor() }

  func setupName() -> some View {
    NavigationStack { DisplayNameView(initialSetup: true) }
  }

  func signedIn() { finishAuthentication(model.signedIn) }

  func named() { finishAuthentication(model.workspace?.account.profile.displayName != nil) }

  private func finishAuthentication(_ accepted: Bool) {
    guard accepted else {
      router.cancelAuthentication()
      return
    }
    Task { await router.resumePendingRoute(model: model) }
  }

  var showingError: Binding<Bool> {
    Binding(get: { model.error != nil }, set: { if !$0 { clearError() } })
  }

  func clearError() { model.error = nil }

  func saveRoutes(_ previous: Data, _ value: Data) {
    if restored { savedRoutes = value }
  }

  func accountChanged(_ previous: UUID?, _ next: UUID?) {
    savedAccount = next?.uuidString ?? ""
    router.accountChanged(from: previous, to: next)
  }

  func restore(testing: Bool) {
    guard !restored else { return }
    #if DEBUG
      if testing {
        DevelopmentFixtures.restoreNavigation(
          router,
          savedRoutes: savedRoutes,
          workspace: model.workspace
        )
      } else {
        router.restore(savedRoutes, workspace: model.workspace)
      }
    #else
      router.restore(savedRoutes, workspace: model.workspace)
    #endif
    restored = true
    if router.pendingRoute != nil, model.workspace != nil { finishAuthentication(true) }
  }

  func open(_ url: URL) {
    Task { await router.handle(url, model: model) }
  }

  @ViewBuilder
  private var connectionBanner: some View {
    if let banner {
      Button(action: select(.sync)) {
        Label(banner, systemImage: model.offline ? "wifi.slash" : "info.circle")
          .font(.footnote).frame(maxWidth: .infinity, minHeight: 44).padding(.horizontal)
      }.background(.thinMaterial)
    }
  }

  var banner: String? {
    if model.offline { return "Offline — changes stay on this iPhone" }
    if model.workspace?.account.access == .requiresSignIn { return "Sign in to resume syncing" }
    if case .cellular = model.network, model.workspace?.policy.wifiOnly == true {
      return "Waiting for Wi-Fi"
    }
    return nil
  }

  private func path(for tab: AppTab) -> Binding<[SceneDestination]> {
    switch tab {
    case .discover: $router.discoverPath
    case .voyages: $router.voyagePath
    case .sync: $router.syncPath
    case .account: $router.accountPath
    }
  }

  private func destination(_ tab: AppTab) -> some View {
    NavigationStack(path: path(for: tab)) {
      Group {
        switch tab {
        case .discover: DiscoverView()
        case .voyages: MyVoyagesView()
        case .sync: SyncView()
        case .account: AccountView()
        }
      }.navigationDestination(for: SceneDestination.self, destination: accountDestination)
    }.id(tab)
  }

  @ViewBuilder
  func accountDestination(_ destination: SceneDestination) -> some View {
    switch destination {
    case .voyage(let id): RemoteVoyageView(id: id)
    case .profile(let identifier): ProfileView(identifier: identifier)
    case .localVoyage(let id): LocalVoyageView(id: id)
    case .voyageSync(let id): SyncView(voyageId: id)
    case .legal(let id): BundledLegalView(id: id)
    case .conflict(let id):
      if let operation = model.workspace?.operations.first(where: {
        $0.id == id && $0.state == .conflict
      }) {
        ConflictResolutionView(operation: operation)
      } else {
        ContentUnavailableView("This conflict has been resolved", systemImage: "checkmark.circle")
      }
    case .downloads: ManageDownloadsView()
    case .export: ExportVoyagePickerView()
    case .exportVoyage(let id): ExportVoyageView(voyageId: id)
    case .preferences: SyncSettingsView()
    case .help: HelpView()
    case .ownProfile:
      if let id = model.activeAccountId { ProfileView(identifier: id.uuidString) }
    case .displayName: DisplayNameView()
    case .signInMethods: SignInMethodsView()
    case .blocked: BlockedAccountsView()
    case .deletion: DeleteAccountView()
    case .deletionRecovery: DeletionRecoveryView()
    }
  }
}
