import PinVoyagerData
import PinVoyagerDomain
import XCTest

@testable import PinVoyager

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
