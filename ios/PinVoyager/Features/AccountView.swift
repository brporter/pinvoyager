import AuthenticationServices
import PinVoyagerData
import PinVoyagerDomain
import SwiftUI

struct AppVersion {
  let shortVersion: String
  let buildNumber: String

  init(info: [String: Any]? = Bundle.main.infoDictionary) {
    shortVersion = info?["CFBundleShortVersionString"] as? String ?? "0.1"
    buildNumber = info?["CFBundleVersion"] as? String ?? "1"
  }
}

@MainActor
enum SettingsAction {
  static func run(_ operation: @escaping @MainActor () async -> Void) -> () -> Void {
    { Task { await operation() } }
  }

  static func run(
    _ operation: @escaping @MainActor (AppModel) async -> Void,
    model: AppModel
  ) -> () -> Void {
    run { await operation(model) }
  }
}

struct AccountView: View {
  @Environment(AppModel.self)
  private var model

  @Environment(SceneRouter.self)
  private var router

  @State
  private var departure: SignOutPresentation

  init(departure: SignOutPresentation = SignOutPresentation()) {
    _departure = State(initialValue: departure)
  }

  var body: some View {
    Form {
      if let account = model.workspace?.account, account.access == .unlocked {
        if !departure.publishedBeforeSignOut.isEmpty {
          Section("Publication completed before cancellation") {
            Text("The voyage is public. Choose whether to make it private before signing out.")
            Button("Unpublish now and sign out", action: departure.action(.unpublish, model: model))
              .disabled(departure.signingOut || model.offline)
            Button(
              "Leave voyage public and sign out",
              action: departure.action(.keepDrafts, model: model)
            )
            .disabled(departure.signingOut)
            Button("Keep account open", action: departure.keepOpen).disabled(
              departure.signingOut
            )
          }
        }
        if departure.signingOut { ProgressView("Confirming sign out") }
        Section {
          Image("BrandIcon").resizable().scaledToFit().frame(width: 64, height: 64)
            .accessibilityHidden(true)
          Text(account.profile.displayName ?? "Choose your display name").font(.title2.bold())
          if model.offline {
            Label("Saved on this iPhone", systemImage: "iphone")
            Text("Connect to verify your account").font(.footnote)
          } else {
            NavigationLink("View public profile", value: SceneDestination.ownProfile)
            NavigationLink("Change display name", value: SceneDestination.displayName)
            NavigationLink("Sign-in methods", value: SceneDestination.signInMethods)
            NavigationLink("Blocked accounts", value: SceneDestination.blocked)
          }
          LabeledContent("Last verified") { Text(account.verifiedAt, style: .date) }
        }
        Section {
          if account.profile.isSiteAdmin == true {
            Link("Administration website", destination: model.webOrigin.url(path: ["admin"]))
          }
          Button("Sign out", role: .destructive) { departure.confirming = true }.disabled(
            departure.signingOut
          )
          NavigationLink("Delete account", value: SceneDestination.deletion).disabled(
            model.offline
          )
        }
      } else {
        Section {
          ContentUnavailableView {
            Label("Sign in to your account", systemImage: "person.crop.circle")
          } description: {
            Text("Save voyages, manage your photographs and choose when to publish.")
          } actions: {
            Button("Sign in", action: router.requestSignIn).buttonStyle(.borderedProminent)
          }
        }
      }
      if !model.pendingDeletions.isEmpty {
        Section {
          NavigationLink("Account deletion status", value: SceneDestination.deletionRecovery)
        }
      }
      Section {
        NavigationLink("Sync and storage", value: SceneDestination.preferences)
        NavigationLink("Privacy, terms and help", value: SceneDestination.help)
      }
      Section {
        let version = AppVersion()
        Text("PinVoyager \(version.shortVersion) (\(version.buildNumber))").font(.footnote)
      }
    }
    .navigationTitle("Account")
    .task { if !AppBootstrap.isUITesting { await model.reloadDeletionRecovery() } }
    .confirmationDialog(
      "Sign out of this account?",
      isPresented: $departure.confirming,
      titleVisibility: .visible
    ) {
      if !departure.armedPublicationIds(in: model.workspace).isEmpty {
        if !model.offline {
          Button(
            "Cancel publication and sign out",
            action: departure.action(.cancelPublication, model: model)
          ).disabled(!model.nativeSupported)
        }
        Button(
          "Leave publication scheduled and sign out",
          action: departure.action(.keepDrafts, model: model)
        )
        Button(
          "Delete local drafts and leave publication scheduled",
          role: .destructive,
          action: departure.action(.deleteDrafts, model: model)
        )
      } else {
        Button(
          "Keep drafts on this device and sign out",
          action: departure.action(.keepDrafts, model: model)
        )
        Button(
          "Delete local drafts and sign out",
          role: .destructive,
          action: departure.action(.deleteDrafts, model: model)
        )
      }
      Button("Cancel", role: .cancel, action: departure.cancelConfirmation)
    } message: {
      Text(
        "Kept drafts remain locked until this account signs in again. A server-accepted publication may still finish. Offline sign-out cannot revoke the server session until you reconnect."
      )
    }
    .onChange(of: model.activeAccountId, departure.keepOpen)
  }
}

@MainActor
@Observable
final class SignOutPresentation {
  enum Choice {
    case keepDrafts, deleteDrafts, cancelPublication, unpublish
  }

  var confirming = false
  private(set) var signingOut = false
  var publishedBeforeSignOut: Set<UUID> = []

  func keepOpen() { publishedBeforeSignOut = [] }
  func cancelConfirmation() { confirming = false }

  func armedPublicationIds(in state: Workspace?) -> Set<UUID> {
    guard let state else { return [] }
    return Set(state.publicationIntents.filter { state.publicationMayProceed($0) }.map(\.id))
  }

  func action(_ choice: Choice, model: AppModel) -> () -> Void {
    { self.start(choice, model: model) }
  }

  @discardableResult
  func start(_ choice: Choice, model: AppModel) -> Task<Void, Never>? {
    guard !signingOut, let account = model.activeAccountId else { return nil }
    let ids = armedPublicationIds(in: model.workspace)
    signingOut = true
    return Task {
      defer { signingOut = false }
      guard model.activeAccountId == account else { return }
      switch choice {
      case .keepDrafts: await model.signOut()
      case .deleteDrafts: await model.signOut(purge: true)
      case .cancelPublication:
        if case .published(let voyages) = await model.cancelPublicationAndSignOut(intentIds: ids) {
          publishedBeforeSignOut = voyages
        }
      case .unpublish:
        _ = await model.unpublishAndSignOut(voyageIds: publishedBeforeSignOut)
      }
    }
  }
}

extension SceneRouter {
  func requestSignIn() { showingSignIn = true }

  func cancelSignIn(linking: Bool, dismiss: @escaping @MainActor () -> Void) -> () -> Void {
    {
      if !linking { self.cancelAuthentication() }
      dismiss()
    }
  }
}

struct SignInView: View {
  @Environment(AppModel.self)
  private var model

  @Environment(SceneRouter.self)
  private var router

  @Environment(\.dismiss)
  private var dismiss

  var linking = false

  private var busy: Bool { presentation?.busy == true }

  private var error: String? { presentation?.error }

  @Environment(WindowContext.self)
  private var window

  @State
  private var presentation: AuthenticationPresentation?

  init(linking: Bool = false, presentation: AuthenticationPresentation? = nil) {
    self.linking = linking
    _presentation = State(initialValue: presentation)
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          Image("BrandIcon").resizable().scaledToFit().frame(width: 80, height: 80).frame(
            maxWidth: .infinity
          ).accessibilityHidden(true)
          Text(linking ? "Link a sign-in method" : "Sign in to PinVoyager").font(.title2.bold())
          if model.offline {
            Text("Connect to sign in")
          } else if model.capabilityChecked && !model.nativeAuthenticationAvailable {
            Text(
              "Native sign-in is not available on this server yet. Public voyages remain available in Discover."
            )
          }
          VStack(spacing: 12) {
            ForEach(
              ["apple", "google", "microsoft"].filter {
                model.capabilities?.providers.contains($0) == true
              },
              id: \.self
            ) { provider in
              ProviderSignInButton(
                provider: provider,
                action: AccountAuthentication.signInAction(
                  provider: provider,
                  linking: linking,
                  model: model,
                  window: window,
                  presentation: $presentation,
                  completed: dismiss.callAsFunction
                )
              ).disabled(
                busy || model.offline || !model.nativeAuthenticationAvailable
                  || (provider == "apple" && model.capabilities?.nativeAppleAuthentication != true)
              ).listRowSeparator(.hidden)
            }
          }
          if busy { ProgressView("Finishing sign-in") }
          if let error { ErrorNotice(message: error) }
          Button("Refresh sign-in options", action: SettingsAction.run(model.checkCapabilities))
            .disabled(
              busy || model.offline
            )
        }
        Section {
          Link("Terms", destination: model.webOrigin.url(path: ["terms"]))
          Link("Privacy", destination: model.webOrigin.url(path: ["privacy"]))
        }
      }.navigationTitle(linking ? "Sign-in methods" : "Sign in").toolbar {
        Button(
          "Cancel",
          action: router.cancelSignIn(linking: linking, dismiss: dismiss.callAsFunction)
        ).disabled(busy)
      }
    }.task { await model.checkCapabilities() }.interactiveDismissDisabled(busy)
  }
}

@MainActor
struct AccountAuthentication {
  private let model: AppModel
  private let account: UUID?
  private let generation: Int?
  let presentation: AuthenticationPresentation

  init(model: AppModel, window: WindowContext, presentation: AuthenticationPresentation?) {
    self.model = model
    account = model.activeAccountId
    generation = model.workspace?.account.generation
    self.presentation =
      presentation
      ?? AuthenticationPresentation(
        authentication: model.authentication,
        browser: BrowserAuthentication(anchor: window.anchor),
        apple: SystemAppleAuthorization(anchor: window.anchor)
      )
  }

  // Take the account snapshot when the user taps, not while the provider list is built.
  static func signInAction(
    provider: String,
    linking: Bool,
    model: AppModel,
    window: WindowContext,
    presentation: Binding<AuthenticationPresentation?>,
    completed: @escaping @MainActor () -> Void
  ) -> () -> Void {
    {
      let attempt = Self(model: model, window: window, presentation: presentation.wrappedValue)
      presentation.wrappedValue = attempt.presentation
      Task {
        if await attempt.signIn(provider: provider, linking: linking) { completed() }
      }
    }
  }

  static func deletionAction(
    provider: String,
    model: AppModel,
    window: WindowContext,
    presentation: Binding<AuthenticationPresentation?>,
    deletion: DeletionPreparation
  ) -> () -> Void {
    {
      guard model.activeAccountId != nil else { return }
      let attempt = Self(model: model, window: window, presentation: presentation.wrappedValue)
      presentation.wrappedValue = attempt.presentation
      Task { await attempt.verifyDeletion(provider: provider, deletion: deletion) }
    }
  }

  private func checkSession() throws {
    guard model.activeAccountId == account, model.workspace?.account.generation == generation
    else { throw AuthenticationError.canceled }
  }

  func signIn(provider: String, linking: Bool) async -> Bool {
    await presentation.signIn(
      provider: provider,
      linkingAccountId: linking ? account : nil,
      ephemeral: false
    ) { session in
      try checkSession()
      try await model.acceptSession(session)
    }
  }

  func verifyDeletion(provider: String, deletion: DeletionPreparation) async {
    guard let account else { return }
    deletion.error = nil
    _ = await presentation.reauthenticate(provider: provider, accountId: account) { proof in
      try checkSession()
      deletion.record = try await model.accountDeletion.prepare(
        accountId: account,
        proofToken: proof.proofToken
      )
      await model.reloadDeletionRecovery()
    }
  }
}

struct DisplayNameView: View {
  var initialSetup = false

  @Environment(AppModel.self)
  private var model

  @Environment(\.dismiss)
  private var dismiss

  @State
  private var value = ""

  @State
  private var editor: DisplayNameEditor

  init(initialSetup: Bool = false, editor: DisplayNameEditor = DisplayNameEditor()) {
    self.initialSetup = initialSetup
    _editor = State(initialValue: editor)
  }

  var body: some View {
    Form {
      Section {
        TextField("Display name", text: $value).textInputAutocapitalization(.never)
          .autocorrectionDisabled()
        Text(
          "Use 3–30 letters, digits or hyphens. Start with a letter and end with a letter or digit."
        ).font(.footnote)
        Text("Previous names continue to resolve to your profile.").font(.footnote)
        if let name = try? DisplayName.normalize(value) {
          Text(model.webOrigin.url(path: ["u", name]).absoluteString).font(.caption).textSelection(
            .enabled
          )
        }
        if let error = editor.error { ErrorNotice(message: error) }
        Button(initialSetup ? "Continue" : "Save") {
          Task { if await editor.save(value, model: model) { dismiss() } }
        }.disabled(model.offline || editor.saving)
      }
    }.navigationTitle(initialSetup ? "Choose your display name" : "Display name")
      .toolbar { if initialSetup { Button("Continue browsing", action: dismiss.callAsFunction) } }
      .onAppear {
        value = model.workspace?.account.profile.displayName ?? ""
      }
  }
}

@MainActor
@Observable
final class DisplayNameEditor {
  private(set) var saving = false
  private(set) var error: String?

  func save(_ value: String, model: AppModel) async -> Bool {
    guard !saving else { return false }
    saving = true
    error = nil
    defer { saving = false }
    do {
      try await model.saveDisplayName(value)
      return true
    } catch let error as APIError where error.status == 409 {
      self.error = "That name is unavailable."
    } catch { self.error = error.localizedDescription }
    return false
  }
}

struct SignInMethodsView: View {
  @Environment(AppModel.self)
  private var model

  @State
  private var linking = false

  var body: some View {
    List(["apple", "google", "microsoft"], id: \.self) { provider in
      HStack {
        Text(provider.capitalized)
        Spacer()
        if model.identities.contains(where: { $0.provider == provider }) {
          Label("Linked", systemImage: "checkmark")
        } else {
          Button("Link") { linking = true }.disabled(
            model.offline || !model.nativeAuthenticationAvailable
          )
        }
      }
    }.navigationTitle("Sign-in methods").sheet(isPresented: $linking) { SignInView(linking: true) }
  }
}

struct BlockedAccountsView: View {
  @Environment(AppModel.self)
  private var model

  var body: some View {
    List {
      if model.workspace?.blockedAccounts.isEmpty != false { Text("No blocked travelers") }
      ForEach(
        Array(model.workspace?.blockedAccounts ?? []).sorted { $0.uuidString < $1.uuidString },
        id: \.self
      ) { id in
        HStack {
          Text(id.uuidString).font(.caption)
          Spacer()
          Button("Unblock") {
            if let accountId = model.activeAccountId {
              Task { await model.unblockTraveler(id, accountId: accountId) }
            }
          }.disabled(model.offline)
        }
      }
    }.navigationTitle("Blocked accounts")
  }
}

struct DeleteAccountView: View {
  @Environment(AppModel.self)
  private var model

  @Environment(WindowContext.self)
  private var window

  @State
  private var presentation: AuthenticationPresentation?

  @State
  private var deletion: DeletionPreparation

  init(deletion: DeletionPreparation = DeletionPreparation()) {
    _deletion = State(initialValue: deletion)
  }

  private var busy: Bool { deletion.performing || presentation?.busy == true }

  private var prepared: PendingAccountDeletion? { deletion.record }

  var body: some View {
    Form {
      Section {
        Text(
          "Account deletion removes your website voyages, photos, sessions and linked identities. Former display names remain reserved. File cleanup continues after access is removed."
        )
        Text(
          "Export unsynchronized local work first. Local drafts remain locked on this device unless you remove them separately."
        )
        NavigationLink("Export local work", value: SceneDestination.export)
      }
      Section {
        if let prepared, [.confirming, .deleting].contains(prepared.status) {
          Text(prepared.status.message)
          NavigationLink("Check pending deletion", value: SceneDestination.deletionRecovery)
        } else if let prepared, prepared.status == .preparing, prepared.expiresAt > Date() {
          Text(prepared.status.message)
          Button("Retry preparation", action: SettingsAction.run(deletion.retry, model: model))
            .disabled(
              busy || model.offline
            )
          Button(
            "Check preparation status",
            action: SettingsAction.run(deletion.refresh, model: model)
          )
          .disabled(
            busy || model.offline
          )
        } else if let prepared, prepared.expiresAt > Date(), prepared.status == .prepared {
          Text("Your account is ready for deletion. It has not been deleted yet.")
          Button(
            "Confirm account deletion",
            role: .destructive,
            action: deletion.requestConfirmation
          ).disabled(
            busy || model.offline
          )
        } else {
          if model.identities.contains(where: { $0.provider == "apple" }) {
            Text(
              "Verify your linked Apple account so PinVoyager can revoke its authorization before deletion."
            )
          } else {
            Text("Verify a linked sign-in method before confirming deletion.")
          }
          ForEach(providers, id: \.self) { provider in
            Button(
              "Verify with \(provider.capitalized)",
              action: AccountAuthentication.deletionAction(
                provider: provider,
                model: model,
                window: window,
                presentation: $presentation,
                deletion: deletion
              )
            ).disabled(
              busy || model.offline
            )
          }
        }
        if busy { ProgressView("Verifying account deletion") }
        if let error = deletion.error ?? presentation?.error { ErrorNotice(message: error) }
        NavigationLink("Help and contact", value: SceneDestination.help)
      }
    }.navigationTitle("Delete account")
      .confirmationDialog(
        "Permanently delete this account?",
        isPresented: $deletion.confirming,
        titleVisibility: .visible
      ) {
        Button(
          "Delete my account",
          role: .destructive,
          action: SettingsAction.run(deletion.confirm, model: model)
        )
      } message: {
        Text("Your public voyages will be removed and all sessions revoked. This cannot be undone.")
      }
      .task(id: model.activeAccountId) { await deletion.load(model: model) }
      .interactiveDismissDisabled(busy)
  }

  private var providers: [String] {
    DeletionPreparation.providers(model.identities.map(\.provider))
  }
}

struct DeletionRecoveryView: View {
  @Environment(AppModel.self)
  private var model

  var body: some View {
    List {
      ForEach(model.pendingDeletions) { record in
        Section {
          LabeledContent("Deletion request", value: record.id.uuidString).font(.caption)
          Text(record.status.message)
          Button("Check deletion status") {
            Task { await model.refreshDeletion(accountId: record.accountId) }
          }.disabled(model.offline)
          if [.complete, .expired].contains(record.status) {
            Button("Remove this status record", role: .destructive) {
              Task { await model.removeDeletionStatus(record) }
            }
          }
        }
      }
      Text(
        "Status records contain a private recovery credential and remain on this device. The server retains the minimal outcome for 30 days."
      ).font(.footnote)
    }.navigationTitle("Account deletion status")
  }
}

extension AccountDeletionStatus {
  var message: String {
    switch self {
    case .preparing:
      "Checking whether preparation reached the server. Your account has not been confirmed for deletion."
    case .prepared: "Prepared. Your account remains active until you confirm deletion."
    case .confirming: "Checking whether account deletion completed."
    case .deleting: "Public access has been removed. File cleanup continues."
    case .complete: "Account deletion is complete."
    case .expired: "Preparation expired. Authenticate again to prepare a new request."
    }
  }
}

extension AppModel {
  func removeDeletionStatus(_ record: PendingAccountDeletion) async {
    guard [.complete, .expired].contains(record.status) else { return }
    do {
      try await accountDeletion.recovery.remove(accountId: record.accountId)
      await reloadDeletionRecovery()
    } catch { self.error = error.localizedDescription }
  }

  func unblockTraveler(_ id: UUID, accountId: UUID) async {
    await perform {
      try await repository.setBlocked(accountId: accountId, userId: id, blocked: false)
    }
    await sync()
  }
}

@MainActor
@Observable
final class DeletionPreparation {
  var record: PendingAccountDeletion?
  var performing = false
  var error: String?

  static func providers(_ linked: [String]) -> [String] {
    linked.contains("apple") ? ["apple"] : linked
  }

  var confirming = false
  func requestConfirmation() { confirming = true }

  func confirm(model: AppModel) async {
    guard !performing else { return }
    performing = true
    defer { performing = false }
    await model.confirmAccountDeletion()
  }

  func load(model: AppModel) async {
    record = nil
    guard let account = model.activeAccountId else { return }
    let saved = try? await model.accountDeletion.recovery.read(accountId: account)
    if model.activeAccountId == account { record = saved }
  }

  func retry(model: AppModel) async {
    guard let account = model.activeAccountId, !performing else { return }
    performing = true
    error = nil
    defer { performing = false }
    do {
      let updated = try await model.accountDeletion.retryPreparation(accountId: account)
      if model.activeAccountId == account { record = updated }
      await model.reloadDeletionRecovery()
    } catch { self.error = error.localizedDescription }
  }

  func refresh(model: AppModel) async {
    guard let account = model.activeAccountId, !performing else { return }
    performing = true
    error = nil
    defer { performing = false }
    await model.refreshDeletion(accountId: account)
    await load(model: model)
  }
}
