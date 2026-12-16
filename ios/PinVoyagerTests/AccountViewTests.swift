import PinVoyagerDomain
import SwiftUI
import XCTest

@testable import PinVoyager
@testable import PinVoyagerData

private struct SettingsPreferences: DevicePreferences {
  func load() async throws -> SyncPolicy { SyncPolicy() }
  func save(_ policy: SyncPolicy) async throws {}
}

@MainActor
func makeSettingsApp(
  _ state: Workspace,
  vault: FileVault? = nil,
  replies: [HTTPResponse] = []
) async throws -> AppModel {
  let store = try CoreDataWorkspaceStore(url: nil)
  try await store.insert(state)
  let credentials = TestCredentials()
  await credentials.save(SessionCredential(accountId: state.account.id, token: "fixture"))
  let app = AppModel(
    store: store,
    client: APIClient(
      origin: try testOrigin(),
      transport: StubHTTP(replies),
      credentials: credentials
    ),
    credentials: credentials,
    vault: vault,
    deletionRecovery: MemoryDeletionRecovery(),
    devicePreferences: SettingsPreferences()
  )
  app.network = .offline
  app.activeAccountId = state.account.id
  app.workspace = state
  return app
}

@MainActor
final class AccountViewTests: XCTestCase {
  func testDisplayNameConflictKeepsTheEditorOpenAndAllowsRetry() async throws {
    let state = unlockedWorkspace()
    let me = """
      {"user":{"id":"\(state.account.id)","display_name":"new-traveler"},"identities":[]}
      """
    let app = try await makeSettingsApp(
      state,
      replies: [
        response(409, "{}"), response(204, ""), response(200, me),
      ]
    )
    let editor = DisplayNameEditor()
    let offline = await editor.save("offline", model: app)
    XCTAssertFalse(offline)
    XCTAssertNotNil(editor.error)
    app.network = .wifi(constrained: false)
    let conflict = await editor.save("taken", model: app)
    XCTAssertFalse(conflict)
    XCTAssertEqual(editor.error, "That name is unavailable.")
    let saved = await editor.save("New-Traveler", model: app)
    XCTAssertTrue(saved)
    XCTAssertFalse(editor.saving)
    XCTAssertNil(editor.error)
    XCTAssertEqual(app.workspace?.account.profile.displayName, "new-traveler")
  }

  func testDeletionPreparationRetainsRecoverableFailuresAndReloadsTheActiveRecord() async throws {
    let state = unlockedWorkspace()
    let account = state.account.id
    let app = try await makeSettingsApp(
      state,
      replies: [
        response(503, "{}"), response(503, "{}"), response(200, #"{"status":"prepared"}"#),
      ]
    )
    let deletion = DeletionPreparation()
    await deletion.load(model: app)
    XCTAssertNil(deletion.record)
    do {
      _ = try await app.accountDeletion.prepare(accountId: account, proofToken: "test")
      XCTFail("Preparation unexpectedly succeeded")
    } catch let error as APIError { XCTAssertEqual(error.status, 503) }
    await deletion.load(model: app)
    let original = try XCTUnwrap(deletion.record)
    XCTAssertEqual(original.status, .preparing)
    await deletion.retry(model: app)
    XCTAssertFalse(deletion.performing)
    XCTAssertNotNil(deletion.error)
    XCTAssertEqual(deletion.record?.id, original.id)
    await deletion.refresh(model: app)
    XCTAssertEqual(deletion.record?.status, .prepared)
    XCTAssertEqual(deletion.record?.id, original.id)
    XCTAssertNil(deletion.error)
    XCTAssertFalse(deletion.performing)
    XCTAssertTrue(app.signedIn)
    app.activeAccountId = nil
    await deletion.load(model: app)
    XCTAssertNil(deletion.record)
  }

  func testDeletionRequiresLinkedAppleWhenPresent() {
    XCTAssertEqual(
      DeletionPreparation.providers(["google", "microsoft"]),
      ["google", "microsoft"]
    )
    XCTAssertEqual(DeletionPreparation.providers(["microsoft", "apple", "google"]), ["apple"])
    XCTAssertTrue(DeletionPreparation.providers([]).isEmpty)
  }

  func testUnblockingQueuesOnlyTheIntendedAccount() async throws {
    var state = unlockedWorkspace()
    let selected = UUID()
    let retained = UUID()
    state.blockedAccounts = [selected, retained]
    let app = try await makeSettingsApp(state)
    await app.unblockTraveler(selected, accountId: state.account.id)
    // The block remains in force until the server confirms the change.
    XCTAssertEqual(app.workspace?.blockedAccounts, [selected, retained])
    XCTAssertEqual(app.workspace?.operations.first?.kind, .block(userId: selected, blocked: false))
  }
}

extension AccountViewTests {
  func testSigningOutLocksOrDeletesOnlyTheChosenDraftsAndRejectsDoubleTaps() async throws {
    for purge in [false, true] {
      let state = workspaceWithPhotos()
      let account = state.account.id
      let app = try await makeSettingsApp(state)
      let action = SignOutPresentation()
      XCTAssertTrue(action.armedPublicationIds(in: nil).isEmpty)
      let task = try XCTUnwrap(action.start(purge ? .deleteDrafts : .keepDrafts, model: app))
      XCTAssertTrue(action.signingOut)
      XCTAssertNil(action.start(.deleteDrafts, model: app))
      await task.value
      XCTAssertFalse(action.signingOut)
      XCTAssertNil(app.activeAccountId)
      XCTAssertNil(action.start(.keepDrafts, model: app))
      let accounts = try await app.store.accountIds()
      XCTAssertEqual(accounts, purge ? [] : [account])
      if !purge {
        let saved = try await app.store.read(accountId: account)
        XCTAssertEqual(saved.account.access, .locked)
        XCTAssertEqual(saved.photos.count, state.photos.count)
      }
    }
  }

  func testPendingSignOutDoesNotTouchAReplacementAccount() async throws {
    let state = workspaceWithPhotos()
    let app = try await makeSettingsApp(state)
    let replacement = unlockedWorkspace()
    try await app.store.insert(replacement)
    let action = SignOutPresentation()
    let task = try XCTUnwrap(action.start(.deleteDrafts, model: app))
    app.activeAccountId = replacement.account.id
    app.workspace = replacement
    await task.value
    XCTAssertEqual(app.activeAccountId, replacement.account.id)
    let accounts = try await app.store.accountIds()
    XCTAssertEqual(Set(accounts), [state.account.id, replacement.account.id])
    XCTAssertFalse(action.signingOut)
  }

  func testPublicationWinningCancellationNeedsAnotherChoiceBeforeSignOut() async throws {
    var state = workspaceWithPhotos(remote: true)
    let voyage = state.voyages[0]
    var intent = try PublicationIntent.review(voyage: voyage, photos: state.photos, at: Date())
    let remoteId = UUID()
    intent.serverId = remoteId
    intent.status = .processing
    state.publicationIntents = [intent]
    var operation = OutboxOperation(
      accountId: state.account.id,
      generation: 0,
      voyageId: voyage.id,
      kind: .publish(intentId: intent.id)
    )
    operation.state = .applied
    state.operations = [operation]
    let app = try await makeSettingsApp(state, replies: [response(204, "")])
    app.network = .wifi(constrained: false)
    app.capabilities = try APIJSON.decoder().decode(
      ClientCapabilities.self,
      from: Data(
        contentsOf: Fixtures.directory("api").appendingPathComponent("native_capabilities.json")
      )
    )
    let remote = StubSyncRemote()
    let receipt = OperationReceipt.publication(
      intentId: remoteId,
      status: .published,
      revision: "7",
      confirmedPublished: true
    )
    await remote.setPublicationResult(receipt)
    await remote.setOutcomes([receipt])
    app.coordinators[state.account.id] = SyncCoordinator(store: app.store, remote: remote)
    let action = SignOutPresentation()
    XCTAssertEqual(action.armedPublicationIds(in: app.workspace), [intent.id])
    await action.start(.cancelPublication, model: app)?.value
    XCTAssertEqual(action.publishedBeforeSignOut, [voyage.id])
    XCTAssertTrue(app.signedIn)
    let window = try hostFeature(AccountView(departure: action), app: app, router: SceneRouter())
    defer { window.isHidden = true }
    await remote.setOutcomes([
      .applied(targetId: try XCTUnwrap(voyage.serverId), revision: "8", previousRevision: "7")
    ])
    await action.start(.unpublish, model: app)?.value
    XCTAssertFalse(app.signedIn)
    let saved = try await app.store.read(accountId: state.account.id)
    XCTAssertFalse(saved.voyages[0].confirmedPublished)
  }

  func testDeletionScreenRestoresOnlyActiveRecordAndKeepsItUntilCompletion() async throws {
    let state = unlockedWorkspace()
    let id = UUID()
    let account = state.account.id
    let app = try await makeSettingsApp(
      state,
      replies: [
        response(200, "{\"id\":\"\(id)\",\"status\":\"complete\"}"), response(204, ""),
      ]
    )
    var record = PendingAccountDeletion(
      id: id,
      accountId: account,
      statusCapability: "fixture",
      proofToken: nil,
      appleProofToken: nil,
      status: .preparing,
      expiresAt: Date().addingTimeInterval(3600)
    )
    for status in [AccountDeletionStatus.preparing, .confirming, .deleting, .prepared] {
      record.status = status
      try await app.accountDeletion.recovery.save(record)
      let deletion = DeletionPreparation()
      let window = try hostFeature(
        DeleteAccountView(deletion: deletion),
        app: app,
        router: SceneRouter()
      )
      defer { window.isHidden = true }
      try await awaitFeature { deletion.record != nil }
      XCTAssertEqual(deletion.record, record)
      await app.removeDeletionStatus(record)
      let retained = try await app.accountDeletion.recovery.read(accountId: account)
      XCTAssertEqual(retained, record)
    }
    let deletion = DeletionPreparation()
    await deletion.load(model: app)
    app.network = .wifi(constrained: false)
    deletion.requestConfirmation()
    XCTAssertTrue(deletion.confirming)
    XCTAssertTrue(app.signedIn)
    let confirm = SettingsAction.run(deletion.confirm, model: app)
    confirm()
    try await awaitFeature {
      app.pendingDeletions.first?.status == .complete && !deletion.performing
    }
    XCTAssertFalse(deletion.performing)
    XCTAssertNil(app.activeAccountId)
    let terminal = try XCTUnwrap(app.pendingDeletions.first)
    XCTAssertEqual(terminal.status, .complete)
    let window = try hostFeature(DeletionRecoveryView(), app: app, router: SceneRouter())
    defer { window.isHidden = true }
    await app.removeDeletionStatus(terminal)
    XCTAssertTrue(app.pendingDeletions.isEmpty)
  }

  func testReviewingLinkedIdentitiesLeavesCredentialsAndRecoveryUntouched() async throws {
    let state = unlockedWorkspace()
    let app = try await makeSettingsApp(state)
    app.identities = [
      LinkedIdentity(provider: "apple", linkedAt: "2026-01-01", lastSeenAt: "2026-01-01")
    ]
    let router = SceneRouter()
    for view in [
      AnyView(SignInMethodsView()), AnyView(DeleteAccountView()),
      AnyView(DisplayNameView(initialSetup: true)), AnyView(SignInView(linking: true)),
    ] {
      let window = try hostFeature(view, app: app, router: router)
      defer { window.isHidden = true }
      await Task.yield()
      XCTAssertTrue(app.signedIn)
      XCTAssertFalse(router.showingSignIn)
    }
    let records = try await app.accountDeletion.recovery.all()
    XCTAssertTrue(records.isEmpty)
    XCTAssertEqual(app.identities.map(\.provider), ["apple"])
  }
}

@MainActor
private final class AccountCallbackBrowser: BrowserAuthenticating {
  let transport: StubHTTP
  init(_ transport: StubHTTP) { self.transport = transport }

  func open(_ url: URL, ephemeral: Bool) async throws -> URL {
    XCTAssertFalse(ephemeral)
    let requests = await transport.requests
    let bytes = try XCTUnwrap(requests.first?.httpBody)
    let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    let state = try XCTUnwrap(payload["state"] as? String)
    return try XCTUnwrap(URL(string: "pinvoyager://auth/callback?code=fixture&state=\(state)"))
  }
}

extension AccountViewTests {
  private func authenticationAttempt(
    _ app: AppModel,
    reply: HTTPResponse
  ) throws -> AccountAuthentication {
    let id = UUID()
    let transport = StubHTTP([
      response(
        201,
        "{\"attempt_id\":\"\(id)\",\"browser_start_url\":\"https://pinvoyager.com/auth/native/attempts/\(id)/start\"}"
      ), reply,
    ])
    let auth = NativeAuthentication(
      client: APIClient(
        origin: try testOrigin(),
        transport: transport,
        credentials: app.credentials
      ),
      credentials: app.credentials
    )
    let presentation = AuthenticationPresentation(
      authentication: auth,
      browser: AccountCallbackBrowser(transport)
    )
    return AccountAuthentication(model: app, window: WindowContext(), presentation: presentation)
  }

  func testBrowserExchangeAcceptsOnlyTheSessionThatStartedIt() async throws {
    let bytes = try Data(
      contentsOf: Fixtures.directory("api").appendingPathComponent("native_session_exchange.json")
    )
    let session = try APIJSON.decoder().decode(SessionExchange.self, from: bytes)
    for stale in [false, true] {
      let state = unlockedWorkspace()
      let app = try await makeSettingsApp(state)
      app.activeAccountId = nil
      app.workspace = nil
      let attempt = try authenticationAttempt(app, reply: HTTPResponse(status: 200, body: bytes))
      if stale {
        app.activeAccountId = state.account.id
        app.workspace = state
      }
      let accepted = await attempt.signIn(provider: "google", linking: false)
      XCTAssertEqual(accepted, !stale)
      XCTAssertEqual(app.activeAccountId, stale ? state.account.id : session.user.id)
      XCTAssertFalse(attempt.presentation.busy)
      XCTAssertEqual(app.identities.map(\.provider), stale ? [] : ["google"])
    }
  }

  func testDeletionProofCannotPrepareForANewerAccountGeneration() async throws {
    for stale in [false, true] {
      let state = unlockedWorkspace()
      let app = try await makeSettingsApp(state, replies: [response(503, "{}")])
      let reply = response(
        200,
        "{\"proof_token\":\"proof\",\"account_id\":\"\(state.account.id)\",\"purpose\":\"account_deletion\",\"provider\":\"google\",\"expires_at\":\"2036-11-01T00:00:00Z\"}"
      )
      let attempt = try authenticationAttempt(app, reply: reply)
      if stale { app.workspace?.account.generation += 1 }
      let deletion = DeletionPreparation()
      deletion.error = "Earlier failure"
      await attempt.verifyDeletion(provider: "google", deletion: deletion)
      let record = try await app.accountDeletion.recovery.read(accountId: state.account.id)
      XCTAssertNil(deletion.error)
      XCTAssertEqual(record?.status, stale ? nil : .preparing)
      XCTAssertEqual(record?.proofToken, stale ? nil : "proof")
      XCTAssertTrue(app.signedIn)
    }
  }
}

extension AccountViewTests {
  func testSuccessfulDeletionRetryUpdatesRecoveryListAndDiscardsBothProofs() async throws {
    let state = unlockedWorkspace()
    let account = state.account.id
    let record = PendingAccountDeletion(
      id: UUID(),
      accountId: account,
      statusCapability: "fixture",
      proofToken: "proof",
      appleProofToken: "apple-proof",
      status: .preparing,
      expiresAt: Date().addingTimeInterval(600)
    )
    let prepared = response(
      200,
      "{\"id\":\"\(record.id)\",\"status\":\"prepared\",\"expires_at\":\"2036-01-01T00:00:00Z\"}"
    )
    let app = try await makeSettingsApp(state, replies: [prepared])
    try await app.accountDeletion.recovery.save(record)
    app.network = .wifi(constrained: false)
    let deletion = DeletionPreparation()
    await deletion.load(model: app)
    XCTAssertEqual(deletion.record?.status, .preparing)
    await deletion.retry(model: app)
    XCTAssertFalse(deletion.performing)
    XCTAssertNil(deletion.error)
    let saved = try XCTUnwrap(deletion.record)
    XCTAssertEqual(saved.status, .prepared)
    XCTAssertEqual(saved.id, record.id)
    XCTAssertNil(saved.proofToken)
    XCTAssertNil(saved.appleProofToken)
    XCTAssertEqual(app.pendingDeletions, [saved])
    let window = try hostFeature(AccountView(), app: app, router: SceneRouter())
    defer { window.isHidden = true }
    XCTAssertTrue(app.signedIn)
    XCTAssertEqual(app.activeAccountId, account)
  }

  func testProviderScreenUsesServerOptionsWithoutStartingAuthentication() async throws {
    let bytes = try Data(
      contentsOf: Fixtures.directory("api").appendingPathComponent("native_capabilities.json")
    )
    var body = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    body["providers"] = ["apple", "google", "microsoft"]
    let capabilities = HTTPResponse(
      status: 200,
      body: try JSONSerialization.data(withJSONObject: body)
    )
    let state = unlockedWorkspace()
    let app = try await makeSettingsApp(state, replies: [capabilities])
    app.network = .wifi(constrained: false)
    let window = try hostFeature(SignInView(linking: true), app: app, router: SceneRouter())
    defer { window.isHidden = true }
    try await awaitFeature { app.capabilityChecked }
    XCTAssertEqual(Set(app.capabilities?.providers ?? []), ["apple", "google", "microsoft"])
    XCTAssertEqual(app.capabilities?.nativeAppleAuthentication, false)
    let attempt = AccountAuthentication(model: app, window: WindowContext(), presentation: nil)
    XCTAssertFalse(attempt.presentation.busy)
    XCTAssertNil(attempt.presentation.error)
    let credential = try await app.credentials.read(accountId: state.account.id)
    XCTAssertEqual(credential?.token, "fixture")
    XCTAssertTrue(app.identities.isEmpty)
    XCTAssertNil(app.error)
  }
}

private struct PreparingAccountTransport: HTTPTransport {
  func send(_ request: URLRequest) async throws -> HTTPResponse {
    guard request.url?.path == "/api/me/deletion-requests",
      let id = request.value(forHTTPHeaderField: "Idempotency-Key")
    else { throw URLError(.badURL) }
    return response(
      200,
      "{\"id\":\"\(id)\",\"status\":\"prepared\",\"expires_at\":\"2036-09-01T00:00:00Z\"}"
    )
  }
}

extension AccountViewTests {
  func testSignInActionCapturesAccountWhenPressedAndDismissesAfterAcceptance() async throws {
    let app = try await makeSettingsApp(unlockedWorkspace())
    let data = try Data(
      contentsOf: Fixtures.directory("api").appendingPathComponent("native_session_exchange.json")
    )
    let session = try APIJSON.decoder().decode(SessionExchange.self, from: data)
    let attempt = try authenticationAttempt(app, reply: HTTPResponse(status: 200, body: data))
    var accepted = [UUID?]()
    let action = AccountAuthentication.signInAction(
      provider: "google",
      linking: false,
      model: app,
      window: WindowContext(),
      presentation: .constant(attempt.presentation)
    ) {
      accepted.append(app.activeAccountId)
    }
    app.workspace = nil
    app.activeAccountId = nil
    action()
    try await awaitFeature { !accepted.isEmpty }
    XCTAssertEqual(accepted, [session.user.id])
    XCTAssertEqual(app.workspace?.account.id, session.user.id)
    XCTAssertFalse(attempt.presentation.busy)
    XCTAssertNil(attempt.presentation.error)
  }

  func testDeletionActionRequiresAnAccountAndUpdatesRecoveryBeforeConfirmation() async throws {
    let state = unlockedWorkspace()
    let account = state.account.id
    let credentials = TestCredentials()
    let store = try CoreDataWorkspaceStore(url: nil)
    try await store.insert(state)
    await credentials.save(SessionCredential(accountId: account, token: "fixture"))
    let app = AppModel(
      store: store,
      client: APIClient(
        origin: try testOrigin(),
        transport: PreparingAccountTransport(),
        credentials: credentials
      ),
      credentials: credentials,
      deletionRecovery: MemoryDeletionRecovery(),
      devicePreferences: SettingsPreferences()
    )
    let reply = response(
      200,
      "{\"proof_token\":\"proof\",\"account_id\":\"\(account)\",\"purpose\":\"account_deletion\",\"provider\":\"google\",\"expires_at\":\"2036-11-01T00:00:00Z\"}"
    )
    let attempt = try authenticationAttempt(app, reply: reply)
    let deletion = DeletionPreparation()
    let verify = AccountAuthentication.deletionAction(
      provider: "google",
      model: app,
      window: WindowContext(),
      presentation: .constant(attempt.presentation),
      deletion: deletion
    )
    verify()
    XCTAssertFalse(attempt.presentation.busy)
    XCTAssertNil(deletion.record)
    app.workspace = state
    app.activeAccountId = account
    verify()
    try await awaitFeature { !app.pendingDeletions.isEmpty }
    let prepared = try XCTUnwrap(deletion.record)
    XCTAssertEqual(prepared.status, .prepared)
    XCTAssertNil(prepared.proofToken)
    XCTAssertEqual(app.pendingDeletions, [prepared])
    XCTAssertTrue(app.signedIn)
    XCTAssertNil(app.error)
  }

  func testReviewSignOutDialogWithScheduledPublicationKeepsAccountOpen() async throws {
    var state = workspaceWithPhotos(remote: true)
    var intent = try PublicationIntent.review(
      voyage: state.voyages[0],
      photos: state.photos,
      at: Date()
    )
    intent.status = .processing
    intent.serverId = UUID()
    state.publicationIntents = [intent]
    let app = try await makeSettingsApp(state)
    app.network = .wifi(constrained: false)
    let departure = SignOutPresentation()
    let buttons = FeatureButtons()
    let window = try hostFeature(
      AccountView(departure: departure).buttonStyle(FeatureButtons.Style(buttons: buttons)).frame(
        height: 1700
      ),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await buttons.pressLast(role: .destructive)
    try await awaitFeature { departure.confirming }
    window.layoutIfNeeded()
    departure.confirming = false
    let stored = try await app.store.read(accountId: state.account.id)
    XCTAssertEqual(stored.publicationIntents.first?.status, .processing)
    XCTAssertTrue(app.signedIn)
    XCTAssertFalse(departure.signingOut)
  }

  func testSignOutActionLocksDraftsWithoutPurging() async throws {
    let state = workspaceWithPhotos()
    let app = try await makeSettingsApp(state)
    let departure = SignOutPresentation()
    let keep = departure.action(.keepDrafts, model: app)
    keep()
    try await awaitFeature { !departure.signingOut }
    XCTAssertNil(app.activeAccountId)
    let saved = try await app.store.read(accountId: state.account.id)
    XCTAssertEqual(saved.account.access, .locked)
    XCTAssertEqual(saved.photos.count, state.photos.count)
  }

  func testUnblockButtonSchedulesExactlyOneChange() async throws {
    var state = unlockedWorkspace()
    let id = UUID()
    state.blockedAccounts = [id]
    let app = try await makeSettingsApp(state)
    app.network = .wifi(constrained: false)
    let buttons = FeatureButtons()
    let window = try hostFeature(
      BlockedAccountsView().buttonStyle(FeatureButtons.Style(buttons: buttons)),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await buttons.pressLast()
    try await awaitFeature { app.workspace?.operations.count == 1 }
    XCTAssertEqual(app.workspace?.operations.first?.kind, .block(userId: id, blocked: false))
    XCTAssertTrue(app.publicAccess.blocked.contains(id))
  }

  func testRecoveryActionsRefreshThenRemoveExpiredRequest() async throws {
    let state = unlockedWorkspace()
    let app = try await makeSettingsApp(state, replies: [response(200, #"{"status":"expired"}"#)])
    let record = PendingAccountDeletion(
      id: UUID(),
      accountId: state.account.id,
      statusCapability: "test",
      proofToken: nil,
      appleProofToken: nil,
      status: .prepared,
      expiresAt: Date().addingTimeInterval(600)
    )
    try await app.accountDeletion.recovery.save(record)
    await app.reloadDeletionRecovery()
    app.network = .wifi(constrained: false)
    let buttons = FeatureButtons()
    let window = try hostFeature(
      DeletionRecoveryView().buttonStyle(FeatureButtons.Style(buttons: buttons)),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await buttons.pressLast()
    try await awaitFeature { app.pendingDeletions.first?.status == .expired }
    try await buttons.pressLast(role: .destructive)
    try await awaitFeature { app.pendingDeletions.isEmpty }
    XCTAssertTrue(app.signedIn)
    XCTAssertNil(app.error)
  }
}

extension AccountViewTests {
  func testDisplayNameSaveButtonReloadsVerifiedProfile() async throws {
    let state = unlockedWorkspace()
    let account = state.account.id
    let app = try await makeSettingsApp(
      state,
      replies: [
        response(204, ""),
        response(
          200,
          "{\"user\":{\"id\":\"\(account)\",\"display_name\":\"alice\",\"is_site_admin\":true},\"identities\":[]}"
        ),
      ]
    )
    app.network = .wifi(constrained: false)
    let buttons = FeatureButtons()
    let window = try hostFeature(
      DisplayNameView().buttonStyle(FeatureButtons.Style(buttons: buttons)),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await buttons.pressLast()
    try await awaitFeature { app.workspace?.account.profile.isSiteAdmin == true }
    XCTAssertEqual(app.workspace?.account.profile.displayName, "alice")
    XCTAssertNil(app.error)
  }

  func testLinkMethodSheetRechecksAvailabilityWithoutChangingIdentities() async throws {
    let app = try await makeSettingsApp(unlockedWorkspace(), replies: [response(404, "{}")])
    let data = try Data(
      contentsOf: Fixtures.directory("api").appendingPathComponent("native_capabilities.json")
    )
    app.capabilities = try APIJSON.decoder().decode(ClientCapabilities.self, from: data)
    app.network = .wifi(constrained: false)
    let buttons = FeatureButtons()
    let window = try hostFeature(
      SignInMethodsView().buttonStyle(FeatureButtons.Style(buttons: buttons)),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    let root = try XCTUnwrap(window.rootViewController)
    try await buttons.pressLast()
    try await awaitFeature {
      app.capabilityChecked && root.presentedViewController?.isBeingPresented == false
    }
    XCTAssertNil(app.capabilities)
    XCTAssertTrue(app.identities.isEmpty)
    XCTAssertTrue(app.signedIn)
    root.dismiss(animated: false)
    try await awaitFeature { root.presentedViewController == nil }
  }
}

extension AccountViewTests {
  func testVersionPresentationUsesBundleValuesAndIndependentFallbacks() {
    let current = AppVersion(info: ["CFBundleShortVersionString": "2.4", "CFBundleVersion": "193"])
    XCTAssertEqual(current.shortVersion, "2.4")
    XCTAssertEqual(current.buildNumber, "193")
    let partial = AppVersion(info: ["CFBundleShortVersionString": "1.5", "CFBundleVersion": 5])
    XCTAssertEqual(partial.shortVersion, "1.5")
    XCTAssertEqual(partial.buildNumber, "1")
    let missing = AppVersion(info: nil)
    XCTAssertEqual(missing.shortVersion, "0.1")
    XCTAssertEqual(missing.buildNumber, "1")
  }

  func testCancelLinkingPreservesPendingNavigationWhileCancelingSignInClearsIt() {
    let router = SceneRouter()
    router.pendingRoute = .createVoyage
    router.requestSignIn()
    var dismissed = 0
    router.cancelSignIn(linking: true) { dismissed += 1 }()
    XCTAssertEqual(dismissed, 1)
    XCTAssertTrue(router.showingSignIn)
    XCTAssertEqual(router.pendingRoute, .createVoyage)
    router.cancelSignIn(linking: false) { dismissed += 1 }()
    XCTAssertEqual(dismissed, 2)
    XCTAssertFalse(router.showingSignIn)
    XCTAssertNil(router.pendingRoute)
  }

  func testCancelingSignOutPreservesPublicationWarningUntilKeepOpen() async throws {
    let state = workspaceWithPhotos(remote: true)
    let app = try await makeSettingsApp(state)
    let departure = SignOutPresentation()
    let voyageId = state.voyages[0].id
    departure.publishedBeforeSignOut = [voyageId]
    departure.confirming = true
    departure.cancelConfirmation()
    XCTAssertFalse(departure.confirming)
    XCTAssertEqual(departure.publishedBeforeSignOut, [voyageId])
    departure.keepOpen()
    XCTAssertTrue(departure.publishedBeforeSignOut.isEmpty)
    XCTAssertFalse(departure.signingOut)
    XCTAssertTrue(app.signedIn)
    let stored = try await app.store.read(accountId: state.account.id)
    XCTAssertEqual(stored.account.access, .unlocked)
  }

  func testMissingProfileAndFailedEditsKeepAccountAccessible() async throws {
    var state = unlockedWorkspace()
    state.account.profile.displayName = nil
    let app = try await makeSettingsApp(state)
    let router = SceneRouter()
    let editor = DisplayNameEditor()
    let saved = await editor.save("traveler", model: app)
    XCTAssertFalse(saved)
    let error = try XCTUnwrap(editor.error)
    let deletion = DeletionPreparation()
    deletion.performing = true
    deletion.error = "Could not verify"
    for view in [
      AnyView(AccountView()), AnyView(DisplayNameView(initialSetup: true, editor: editor)),
      AnyView(DeleteAccountView(deletion: deletion)),
    ] {
      let window = try hostFeature(view.frame(height: 1600), app: app, router: router)
      defer { window.isHidden = true }
      await Task.yield()
      XCTAssertEqual(editor.error, error)
      XCTAssertNil(app.workspace?.account.profile.displayName)
      XCTAssertTrue(app.signedIn)
    }
    XCTAssertNil(deletion.record)
    XCTAssertTrue(app.pendingDeletions.isEmpty)
    app.activeAccountId = nil
    app.workspace = nil
    let guest = try hostFeature(BlockedAccountsView(), app: app, router: router)
    defer { guest.isHidden = true }
    XCTAssertTrue(app.publicAccess.blocked.isEmpty)
    XCTAssertFalse(router.showingSignIn)
  }

  func testSignInShowsProgressAndRecoveryAfterFailedSessionAcceptance() async throws {
    let app = try await makeSettingsApp(
      unlockedWorkspace(),
      replies: [response(404, ""), response(404, "")]
    )
    app.network = .wifi(constrained: false)
    app.workspace = nil
    app.activeAccountId = nil
    let data = try Data(
      contentsOf: Fixtures.directory("api").appendingPathComponent("native_session_exchange.json")
    )
    let presentation = try authenticationAttempt(app, reply: HTTPResponse(status: 200, body: data))
      .presentation
    let router = SceneRouter()
    let accepted = await presentation.signIn(provider: "google", ephemeral: false) { _ in
      let window = try hostFeature(
        SignInView(presentation: presentation).frame(height: 1600),
        app: app,
        router: router
      )
      defer { window.isHidden = true }
      XCTAssertTrue(presentation.busy)
      try await awaitFeature { app.capabilityChecked }
      throw CocoaError(.fileWriteNoPermission)
    }
    XCTAssertFalse(accepted)
    XCTAssertFalse(presentation.busy)
    let error = try XCTUnwrap(presentation.error)
    let failed = try hostFeature(
      SignInView(presentation: presentation).frame(height: 1600),
      app: app,
      router: router
    )
    defer { failed.isHidden = true }
    XCTAssertEqual(presentation.error, error)
    XCTAssertNil(app.activeAccountId)
    XCTAssertFalse(app.signedIn)
  }

  func testRefreshOptionsActionRecoversFromUnsupportedServer() async throws {
    let bytes = try Data(
      contentsOf: Fixtures.directory("api").appendingPathComponent("native_capabilities.json")
    )
    let app = try await makeSettingsApp(
      unlockedWorkspace(),
      replies: [response(404, ""), HTTPResponse(status: 200, body: bytes)]
    )
    app.network = .wifi(constrained: false)
    let refresh = SettingsAction.run(app.checkCapabilities)
    refresh()
    try await awaitFeature { app.capabilityChecked }
    XCTAssertFalse(app.nativeAuthenticationAvailable)
    refresh()
    try await awaitFeature { app.nativeAuthenticationAvailable }
    XCTAssertTrue(app.nativeSupported)
    XCTAssertNil(app.error)
  }
}
