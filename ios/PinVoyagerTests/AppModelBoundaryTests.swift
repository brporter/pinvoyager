import PinVoyagerData
import PinVoyagerDomain
import XCTest

@testable import PinVoyager

private actor RenewingAccountTransport: HTTPTransport {
  let store: any WorkspaceStore
  let account: UUID

  init(store: any WorkspaceStore, account: UUID) {
    self.store = store
    self.account = account
  }

  func send(_ request: URLRequest) async throws -> HTTPResponse {
    // Model a second sign-in completing while verification is in flight.
    try await store.update(accountId: account) { state in
      state.account.generation += 1
      state.account.profile.displayName = "renewed"
    }
    return response(200, #"{"user":{"id":"\#(account)","display_name":"stale"},"identities":[]}"#)
  }
}

@MainActor
final class AppModelBoundaryTests: XCTestCase {
  private func app(
    state: Workspace,
    recovery: MemoryDeletionRecovery = MemoryDeletionRecovery(),
    transport: (any WorkspaceStore) -> any HTTPTransport
  ) async throws -> AppModel {
    let store = try CoreDataWorkspaceStore(url: nil)
    try await store.insert(state)
    let credentials = TestCredentials()
    await credentials.save(SessionCredential(accountId: state.account.id, token: "test"))
    let directory = try temporaryDirectory()
    addTeardownBlock { try FileManager.default.removeItem(at: directory) }
    let app = AppModel(
      store: store,
      client: APIClient(
        origin: try testOrigin(),
        transport: transport(store),
        credentials: credentials
      ),
      credentials: credentials,
      vault: try FileVault(root: directory),
      deletionRecovery: recovery
    )
    await app.restore(accountId: state.account.id)
    return app
  }

  func testSuccessfulVerificationCannotOverwriteAReplacementSession() async throws {
    let state = unlockedWorkspace()
    let model = try await app(state: state) { store in
      RenewingAccountTransport(store: store, account: state.account.id)
    }
    await model.verifyAccount()
    await model.reloadWorkspace()
    XCTAssertNil(model.error)
    XCTAssertTrue(model.signedIn)
    XCTAssertEqual(model.workspace?.account.generation, state.account.generation + 1)
    XCTAssertEqual(model.workspace?.account.profile.displayName, "renewed")
  }

  func testConfirmedDeletionSignsOutAndPreservesTheServerReceipt() async throws {
    let state = unlockedWorkspace()
    let recovery = MemoryDeletionRecovery()
    let id = UUID()
    let record = try JSONDecoder().decode(
      PendingAccountDeletion.self,
      from: JSONSerialization.data(withJSONObject: [
        "id": id.uuidString, "accountId": state.account.id.uuidString, "status": "prepared",
        "statusCapability": "fixture",
        "expiresAt": Date().addingTimeInterval(600).timeIntervalSinceReferenceDate,
      ])
    )
    await recovery.save(record)
    let transport = StubHTTP([
      response(200, #"{"id":"\#(id)","status":"deleting"}"#), response(204, ""),
    ])
    let model = try await app(state: state, recovery: recovery) { _ in transport }
    await model.confirmAccountDeletion()
    XCTAssertNil(model.error)
    XCTAssertNil(model.activeAccountId)
    XCTAssertNil(model.workspace)
    XCTAssertEqual(model.pendingDeletions.first?.status, .deleting)
    XCTAssertEqual(model.pendingDeletions.first?.id, id)
    let saved = try await model.store.read(accountId: state.account.id)
    XCTAssertEqual(saved.account.access, .locked)
    XCTAssertTrue(saved.policy.paused)
    let credential = try await model.credentials.read(accountId: state.account.id)
    XCTAssertNil(credential)
  }

  func testPendingUnblockDoesNotExposeHiddenAuthorBeforeConfirmation() async throws {
    let body = try Data(
      contentsOf: Fixtures.directory("api").appendingPathComponent("voyage_list.json")
    )
    let page = try APIJSON.decoder().decode(VoyagePage.self, from: body)
    let author = try XCTUnwrap(page.voyages.first?.ownerId)
    var state = unlockedWorkspace()
    state.blockedAccounts = [author]
    state.operations = [
      OutboxOperation(
        accountId: state.account.id,
        generation: 0,
        voyageId: nil,
        kind: .block(userId: author, blocked: false)
      )
    ]
    let model = try await app(state: state) { _ in StubHTTP([response(200, #"{"user_ids":[]}"#)]) }
    model.discover = page.voyages
    XCTAssertFalse(model.publicAccess.pendingBlocks)
    await model.reconcileBlocks()
    XCTAssertNil(model.error)
    XCTAssertTrue(model.publicAccess.blocked.contains(author))
    XCTAssertFalse(model.discover.contains { $0.ownerId == author })
    XCTAssertEqual(model.discover.map(\.id), page.voyages.filter { $0.ownerId != author }.map(\.id))
  }

  func testDuplicatePhotoMetadataUsesLastKnownPrivateCoordinates() async throws {
    let directory = Fixtures.directory("api")
    let raw = try Data(contentsOf: directory.appendingPathComponent("voyage_detail.json"))
    let detail = try APIJSON.decoder().decode(RemoteVoyage.self, from: raw)
    let photos = try Data(contentsOf: directory.appendingPathComponent("photo_list.json"))
    var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: photos) as? [String: Any])
    var rows = try XCTUnwrap(payload["photos"] as? [[String: Any]])
    var updated = try XCTUnwrap(rows.first)
    let id = try XCTUnwrap((updated["id"] as? String).flatMap(UUID.init(uuidString:)))
    updated["latitude"] = 13.5
    updated["longitude"] = -65.75
    updated["placed"] = true
    rows.append(updated)
    payload["photos"] = rows
    let metadata = try JSONSerialization.data(withJSONObject: payload)
    var state = Workspace(
      account: LocalAccount(profile: UserProfile(id: detail.ownerId, displayName: "alice"))
    )
    var voyage = LocalVoyage(ownerId: detail.ownerId, fields: detail.fields)
    voyage.serverId = detail.id
    state.voyages = [voyage]
    let model = try await app(state: state) { _ in
      StubHTTP([HTTPResponse(status: 200, body: raw), HTTPResponse(status: 200, body: metadata)])
    }
    await model.refreshVoyage(voyage.id)
    XCTAssertNil(model.error)
    let matching = try XCTUnwrap(model.workspace?.photos.filter { $0.serverId == id })
    XCTAssertEqual(matching.count, 1)
    XCTAssertEqual(matching.first?.coordinate, Coordinate(latitude: 13.5, longitude: -65.75))
  }

  func testDuplicateSyncRequestDoesNotStartASecondCoordinator() async throws {
    let state = unlockedWorkspace()
    let transport = StubHTTP([])
    let model = try await app(state: state) { _ in transport }
    model.capabilities = try APIJSON.decoder().decode(
      ClientCapabilities.self,
      from: Data(
        contentsOf: Fixtures.directory("api").appendingPathComponent("native_capabilities.json")
      )
    )
    XCTAssertTrue(model.nativeAuthenticationAvailable)
    model.syncing = true
    await model.sync()
    let requests = await transport.requests
    XCTAssertTrue(requests.isEmpty)
    XCTAssertTrue(model.coordinators.isEmpty)
    XCTAssertTrue(model.syncing)
  }
}

extension AppModelBoundaryTests {
  func testLockDuringStorageCleanupProtectsOriginalsAndDropsStaleWorkspace() async throws {
    let state = workspaceWithPhotos(remote: true)
    let model = try await app(state: state) { _ in StubHTTP([]) }
    try await model.repository.lock(accountId: state.account.id)
    await model.removeUploadedOriginals()
    XCTAssertEqual(model.error, WorkspaceError.locked.localizedDescription)
    XCTAssertNil(model.workspace)
    let persisted = try await model.store.read(accountId: state.account.id)
    XCTAssertEqual(persisted.account.access, .locked)
    XCTAssertEqual(
      Set(persisted.photos.compactMap { $0.source?.relativePath }),
      Set(state.photos.compactMap { $0.source?.relativePath })
    )
  }

  func testUnsubmittedPublicationCanBeCanceledLocallyBeforeLogout() async throws {
    var state = workspaceWithPhotos(remote: true)
    let intent = try PublicationIntent.review(
      voyage: state.voyages[0],
      photos: state.photos,
      at: Date()
    )
    XCTAssertEqual(intent.status, .queued)
    state.publicationIntents = [intent]
    state.operations = [
      OutboxOperation(
        accountId: state.account.id,
        generation: 0,
        voyageId: intent.voyageId,
        kind: .publish(intentId: intent.id)
      )
    ]
    let transport = StubHTTP([response(204, "")])
    let model = try await app(state: state) { _ in transport }
    model.capabilities = try APIJSON.decoder().decode(
      ClientCapabilities.self,
      from: Data(
        contentsOf: Fixtures.directory("api").appendingPathComponent("native_capabilities.json")
      )
    )
    let remote = StubSyncRemote()
    model.coordinators[state.account.id] = SyncCoordinator(store: model.store, remote: remote)
    let outcome = await model.cancelPublicationAndSignOut(intentIds: [intent.id])
    XCTAssertEqual(outcome, .signedOut)
    let saved = try await model.store.read(accountId: state.account.id)
    XCTAssertEqual(saved.publicationIntents.first?.status, .canceled)
    XCTAssertEqual(saved.operations.first?.state, .canceled)
    let submissions = await remote.submissions
    XCTAssertTrue(submissions.isEmpty)
    let requests = await transport.requests
    XCTAssertEqual(requests.map { $0.url?.path }, ["/auth/native/logout"])
  }
}

extension AppModelBoundaryTests {
  func testBlockRefreshKeepsUnblockedVoyagesVisible() async throws {
    let body = try Data(
      contentsOf: Fixtures.directory("api").appendingPathComponent("voyage_list.json")
    )
    let page = try APIJSON.decoder().decode(VoyagePage.self, from: body)
    XCTAssertFalse(page.voyages.isEmpty)
    let model = try await app(state: unlockedWorkspace()) { _ in
      StubHTTP([response(200, #"{"user_ids":[]}"#)])
    }
    model.discover = page.voyages
    await model.reconcileBlocks()
    XCTAssertNil(model.error)
    XCTAssertEqual(model.discover.map(\.id), page.voyages.map(\.id))
  }

  func testSyncReportsRemovedWorkspaceAndRecoversAfterRestore() async throws {
    let state = unlockedWorkspace()
    let model = try await app(state: state) { _ in StubHTTP([]) }
    model.capabilities = try APIJSON.decoder().decode(
      ClientCapabilities.self,
      from: Data(
        contentsOf: Fixtures.directory("api").appendingPathComponent("native_capabilities.json")
      )
    )
    try await model.store.remove(accountId: state.account.id)
    await model.sync()
    XCTAssertNotNil(model.error)
    XCTAssertFalse(model.syncing)
    try await model.store.insert(state)
    await model.reloadWorkspace()
    XCTAssertEqual(model.workspace?.account.id, state.account.id)
  }
}
