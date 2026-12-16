import PinVoyagerData
import PinVoyagerDomain
import XCTest

@testable import PinVoyager

private struct ReadOnlyPreferences: DevicePreferences {
  func load() async throws -> SyncPolicy { SyncPolicy() }

  func save(_ policy: SyncPolicy) async throws { throw CocoaError(.fileWriteNoPermission) }
}

@MainActor
final class AccountRecoveryModelTests: XCTestCase {
  private func makeApp(
    _ state: Workspace,
    replies: [HTTPResponse],
    recovery: MemoryDeletionRecovery = MemoryDeletionRecovery()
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
      deletionRecovery: recovery,
      devicePreferences: ReadOnlyPreferences()
    )
    await app.restore(accountId: state.account.id)
    return app
  }

  func testUnpublishingChecksFinalVisibilityBeforeRevokingCredentials() async throws {
    for stillPublic in [false, true] {
      var state = workspaceWithPhotos(remote: true)
      state.voyages[0].confirmedPublished = true
      let voyage = state.voyages[0]
      let remote = StubSyncRemote()
      await remote.setCurrentVisibility(stillPublic)
      await remote.setOutcomes([.applied(targetId: try XCTUnwrap(voyage.serverId), revision: "8")])
      let app = try await makeApp(state, replies: [response(204, "")])
      app.capabilities = try APIJSON.decoder().decode(
        ClientCapabilities.self,
        from: Data(
          contentsOf: Fixtures.directory("api").appendingPathComponent("native_capabilities.json")
        )
      )
      app.coordinators[state.account.id] = SyncCoordinator(store: app.store, remote: remote)
      let completed = await app.unpublishAndSignOut(voyageIds: [voyage.id])
      XCTAssertEqual(completed, !stillPublic)
      XCTAssertEqual(app.signedIn, stillPublic)
      let credential = try await app.credentials.read(accountId: state.account.id)
      XCTAssertEqual(credential != nil, stillPublic)
      let saved = try await app.store.read(accountId: state.account.id)
      XCTAssertEqual(saved.voyages.first?.confirmedPublished, stillPublic)
      XCTAssertEqual(saved.account.access, stillPublic ? .unlocked : .locked)
    }
  }

  func testLostDeletionPreparationsAreRecoveredInStableOrderAndRemainAccountScoped()
    async throws
  {
    let state = unlockedWorkspace()
    let other = unlockedWorkspace()
    let recovery = MemoryDeletionRecovery()
    for account in [state.account.id, other.account.id] {
      let preparation = try await makeApp(
        account == state.account.id ? state : other,
        replies: [],
        recovery: recovery
      )
      do {
        _ = try await preparation.accountDeletion.prepare(accountId: account, proofToken: "test")
        XCTFail("Preparation unexpectedly completed offline")
      } catch let error as URLError {
        XCTAssertEqual(error.code, .notConnectedToInternet)
      }
    }
    let app = try await makeApp(
      state,
      replies: [
        response(200, #"{"status":"complete"}"#), response(200, #"{"status":"prepared"}"#),
      ],
      recovery: recovery
    )
    await app.reloadDeletionRecovery()
    let records = app.pendingDeletions
    XCTAssertEqual(Set(records.map(\.accountId)), [state.account.id, other.account.id])
    XCTAssertEqual(records.map(\.id.uuidString), records.map(\.id.uuidString).sorted())
    await app.refreshDeletion(accountId: other.account.id)
    XCTAssertTrue(app.signedIn)
    XCTAssertEqual(app.activeAccountId, state.account.id)
    try await app.repository.lock(accountId: state.account.id, pauseSync: true)
    await app.refreshDeletion(accountId: state.account.id)
    XCTAssertNil(app.error)
    XCTAssertEqual(app.workspace?.account.access, .requiresSignIn)
    let finished = try XCTUnwrap(app.pendingDeletions.first { $0.accountId == other.account.id })
    XCTAssertEqual(finished.status, .complete)
    XCTAssertNil(finished.proofToken)
    XCTAssertEqual(app.pendingDeletions.map(\.id), records.map(\.id))
  }

  func testGuestSettingRollbackDoesNotChangeSavedAccountPolicy() async throws {
    let state = unlockedWorkspace()
    let app = try await makeApp(state, replies: [])
    app.changeNetwork(.offline)
    await app.signOut()
    let original = app.guestPolicy
    await app.setPreference(.wifiOnly, value: !original.wifiOnly, accountId: nil)
    XCTAssertEqual(app.guestPolicy, original)
    XCTAssertEqual(app.error, CocoaError(.fileWriteNoPermission).localizedDescription)
    let saved = try await app.store.read(accountId: state.account.id)
    XCTAssertEqual(saved.policy, state.policy)
  }
}
