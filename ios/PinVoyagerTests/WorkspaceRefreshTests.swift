import PinVoyagerData
import PinVoyagerDomain
import XCTest

@testable import PinVoyager

@MainActor
final class WorkspaceRefreshTests: XCTestCase {
  private func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: Fixtures.directory("api").appendingPathComponent(name + ".json"))
  }

  private func model(_ state: Workspace, replies: [HTTPResponse]) async throws -> AppModel {
    let directory = try temporaryDirectory()
    addTeardownBlock { try FileManager.default.removeItem(at: directory) }
    let store = try CoreDataWorkspaceStore(url: nil)
    try await store.insert(state)
    let credentials = TestCredentials()
    await credentials.save(SessionCredential(accountId: state.account.id, token: "fixture"))
    let client = APIClient(
      origin: try testOrigin(),
      transport: StubHTTP(replies),
      credentials: credentials
    )
    let result = AppModel(
      store: store,
      client: client,
      credentials: credentials,
      vault: try FileVault(root: directory)
    )
    await result.restore(accountId: state.account.id)
    return result
  }

  func testListShowsNewestLocalDraftsBeforeRemoteVoyagesAndHidesDeletedItems() async throws {
    var state = unlockedWorkspace()
    let new = LocalVoyage(
      ownerId: state.account.id,
      fields: VoyageFields(title: "New", description: "")
    )
    var old = LocalVoyage(ownerId: state.account.id, fields: new.fields)
    old.updatedAt = .distantPast
    var remote = LocalVoyage(ownerId: state.account.id, fields: new.fields)
    remote.serverId = UUID()
    remote.updatedAt = .distantFuture
    var removed = LocalVoyage(ownerId: state.account.id, fields: new.fields)
    removed.deleted = true
    state.voyages = [remote, old, removed, new]
    let app = try await model(state, replies: [])
    XCTAssertEqual(app.localVoyages.map(\.id), [new.id, old.id, remote.id])
    app.activeAccountId = nil
    await app.reloadWorkspace()
    XCTAssertNil(app.workspace)
    XCTAssertTrue(app.localVoyages.isEmpty)
  }

  func testOwnerListUpdatesCleanMetadataAndStopsOnRepeatedCursor() async throws {
    let raw = try fixture("voyage_list_mine")
    let page = try APIJSON.decoder().decode(VoyagePage.self, from: raw)
    let summary = try XCTUnwrap(page.voyages.first)
    var state = Workspace(
      account: LocalAccount(profile: UserProfile(id: summary.ownerId, displayName: "alice"))
    )
    var voyage = LocalVoyage(
      ownerId: summary.ownerId,
      fields: VoyageFields(title: "Old title", description: "")
    )
    voyage.serverId = summary.id
    state.voyages = [voyage]
    let repeated = String(decoding: raw, as: UTF8.self)
      .replacingOccurrences(of: #""next_before":null"#, with: #""next_before":"repeated""#)
    let app = try await model(
      state,
      replies: [
        HTTPResponse(status: 200, body: raw),
        response(200, repeated),
        response(200, repeated),
      ]
    )
    await app.refreshOwnerList()
    XCTAssertNil(app.error)
    let updated = try XCTUnwrap(app.workspace?.voyages.first { $0.id == voyage.id })
    XCTAssertEqual(updated.fields.title, summary.title)
    XCTAssertEqual(updated.confirmedPublished, summary.published)
    await app.refreshOwnerList()
    XCTAssertEqual(app.error, URLError(.badServerResponse).localizedDescription)
    let persisted = try await app.store.read(accountId: summary.ownerId)
    XCTAssertEqual(persisted.voyages.count, page.voyages.count)
  }

  func testRefreshMatchesServerPhotosAndOnlyReordersCleanVoyages() async throws {
    let raw = try fixture("voyage_detail")
    var detail = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
    detail["revision"] = "19"
    let body = try JSONSerialization.data(withJSONObject: detail)
    let remote = try APIJSON.decoder().decode(RemoteVoyage.self, from: body)
    let first = try XCTUnwrap(remote.photos.first)
    let metadata = try fixture("photo_list")
    for dirty in [false, true] {
      var state = Workspace(
        account: LocalAccount(profile: UserProfile(id: remote.ownerId, displayName: "alice"))
      )
      var local = LocalVoyage(
        ownerId: remote.ownerId,
        fields: VoyageFields(title: "Unsent", description: "Keep")
      )
      local.serverId = remote.id
      local.revision = "18"
      state.voyages.append(local)
      var existing = LocalPhoto(voyageId: local.id, filename: "saved.jpg")
      existing.order = 17
      existing.serverId = first.id
      state.photos = [existing]
      if dirty {
        state.operations.append(
          OutboxOperation(
            accountId: state.account.id,
            generation: 0,
            voyageId: local.id,
            kind: .edit(local.fields),
            expectedRevision: "18"
          )
        )
      }
      let app = try await model(
        state,
        replies: [
          HTTPResponse(status: 200, body: body), HTTPResponse(status: 200, body: metadata),
        ]
      )
      await app.refreshVoyage(local.id)
      XCTAssertNil(app.error)
      let saved = try XCTUnwrap(app.workspace)
      XCTAssertEqual(saved.voyages.first?.revision, dirty ? "18" : "19")
      XCTAssertEqual(saved.voyages.first?.fields, dirty ? local.fields : remote.fields)
      let photos = saved.photos(for: local.id)
      XCTAssertEqual(photos.count, remote.photos.count)
      XCTAssertEqual(photos.first?.id, existing.id)
      XCTAssertEqual(photos.first?.variant, first.variantStatus)
      let expected = dirty ? Array(17..<(17 + photos.count)) : remote.photos.map(\.position)
      XCTAssertEqual(photos.map(\.order), expected)
    }
  }

  func testMissingWebsiteVoyageRetainsOriginalsAndPendingWork() async throws {
    for dirty in [false, true] {
      var state = workspaceWithPhotos(remote: true)
      state.photos[1].source = nil
      let voyage = state.voyages[0]
      if dirty {
        state.operations = [
          OutboxOperation(
            accountId: state.account.id,
            generation: 0,
            voyageId: voyage.id,
            kind: .edit(voyage.fields),
            expectedRevision: voyage.revision
          )
        ]
      }
      let app = try await model(state, replies: [response(404, "{}")])
      await app.refreshVoyage(voyage.id)
      XCTAssertTrue(app.error?.contains("unavailable") == true)
      let saved = try XCTUnwrap(app.workspace)
      let imported = try XCTUnwrap(saved.photos.first { $0.id == state.photos[0].id })
      XCTAssertEqual(imported.source, state.photos[0].source)
      XCTAssertEqual(imported.transfer, dirty ? .accepted : .needsAttention)
      let downloaded = try XCTUnwrap(saved.photos.first { $0.id == state.photos[1].id })
      XCTAssertEqual(downloaded.deleted, !dirty)
      XCTAssertEqual(saved.operations.map(\.id), state.operations.map(\.id))
    }
  }

  func testOfflineNameChangeAndMismatchedServerIdentityLeaveProfileUnchanged() async throws {
    let state = unlockedWorkspace()
    let wrong = #"{"user":{"id":"\#(UUID())","display_name":"other"},"identities":[]}"#
    let app = try await model(state, replies: [response(204, ""), response(200, wrong)])
    app.network = .offline
    do {
      try await app.saveDisplayName("traveler")
      XCTFail("Name change should require a connection")
    } catch AuthenticationError.signInRequired {}
    app.network = .wifi(constrained: false)
    do {
      try await app.saveDisplayName("traveler")
      XCTFail("Accepted a different account")
    } catch WorkspaceError.wrongAccount {}
    let saved = try await app.store.read(accountId: state.account.id)
    XCTAssertEqual(saved.account.profile.displayName, state.account.profile.displayName)
  }
}

extension WorkspaceRefreshTests {
  func testRenewingSessionMakesUncertainAndAttentionOperationsEligibleImmediately() async throws {
    var state = workspaceWithPhotos(remote: true)
    state.account.access = .requiresSignIn
    let id = state.account.id
    let voyage = state.voyages[0]
    for index in state.photos.indices {
      var operation = OutboxOperation(
        accountId: id,
        generation: state.account.generation,
        voyageId: voyage.id,
        kind: .upload(photoId: state.photos[index].id, publicConsent: false)
      )
      operation.state = [.attention, .uncertain, .waiting][index]
      operation.nextAttempt = .distantFuture
      state.operations.append(operation)
    }
    let app = try await model(state, replies: [])
    let session = try APIJSON.decoder().decode(
      SessionExchange.self,
      from: Data(
        """
        {"session_token":"fixture","user":{"id":"\(id)","display_name":"traveler"},
        "identities":[],"idle_deadline":"2026-11-01T00:00:00Z","absolute_deadline":"2026-12-01T00:00:00Z"}
        """.utf8
      )
    )
    try await app.acceptSession(session)
    XCTAssertTrue(app.signedIn)
    let saved = try await app.store.read(accountId: id)
    XCTAssertEqual(saved.account.generation, state.account.generation + 1)
    for operation in saved.operations {
      XCTAssertEqual(
        operation.nextAttempt,
        operation.state == .waiting ? .distantFuture : .distantPast
      )
    }
    XCTAssertEqual(Set(saved.operations.map(\.id)), Set(state.operations.map(\.id)))
  }

  func testPausingAndChangingMeteredNetworkPolicyCancelOnlyAffectedSessions() async throws {
    let state = unlockedWorkspace()
    let app = try await model(state, replies: [])
    app.changeNetwork(.offline)
    var cancelled: [UUID] = []
    app.cancelPersistedTransfers = { cancelled.append($0) }
    var policy = state.policy
    policy.backgroundPreparation.toggle()
    await app.setSyncPolicy(policy)
    XCTAssertTrue(cancelled.isEmpty)
    policy.allowsConstrained.toggle()
    await app.setSyncPolicy(policy)
    policy.paused.toggle()
    await app.setSyncPolicy(policy)
    await app.setSyncPolicy(policy)
    XCTAssertEqual(cancelled, [state.account.id, state.account.id])
    XCTAssertEqual(app.workspace?.policy, policy)
    XCTAssertNil(app.error)
  }

  func testMissingPublicationAndUnknownVoyageCannotCauseSignOut() async throws {
    let state = unlockedWorkspace()
    let app = try await model(state, replies: [])
    app.capabilities = try APIJSON.decoder().decode(
      ClientCapabilities.self,
      from: fixture("native_capabilities")
    )
    let original = try await app.credentials.read(accountId: state.account.id)
    let cancellation = await app.cancelPublicationAndSignOut(intentIds: [UUID()])
    XCTAssertEqual(cancellation, .waiting)
    XCTAssertNotNil(app.error)
    app.error = nil
    let unpublished = await app.unpublishAndSignOut(voyageIds: [UUID()])
    XCTAssertFalse(unpublished)
    XCTAssertNotNil(app.error)
    XCTAssertTrue(app.signedIn)
    let credential = try await app.credentials.read(accountId: state.account.id)
    XCTAssertEqual(credential?.token, original?.token)
    app.error = nil
    app.changeNetwork(.offline)
    let offline = await app.unpublishAndSignOut(voyageIds: [UUID()])
    XCTAssertFalse(offline)
    XCTAssertTrue(app.error?.contains("Connect") == true)
    XCTAssertTrue(app.signedIn)
  }

  func testActivationRefreshesAccountBeforeBlockingAndLoadingDiscovery() async throws {
    let state = unlockedWorkspace()
    let id = state.account.id
    let list = try fixture("voyage_list_mine")
    let page = try APIJSON.decoder().decode(VoyagePage.self, from: list)
    let blocked = try XCTUnwrap(page.voyages.first?.ownerId)
    let app = try await model(
      state,
      replies: [
        response(200, #"{"user":{"id":"\#(id)","display_name":"updated"},"identities":[]}"#),
        HTTPResponse(status: 200, body: try fixture("native_capabilities")),
        response(200, #"{"user_ids":["\#(blocked)"]}"#),
        HTTPResponse(status: 200, body: try fixture("native_capabilities")),
        HTTPResponse(status: 200, body: list),
      ]
    )
    let previous = app.publicAccess
    await app.activate()
    XCTAssertNotEqual(app.publicAccess, previous)
    XCTAssertTrue(app.nativeSupported)
    XCTAssertNil(app.error)
    XCTAssertEqual(app.workspace?.account.profile.displayName, "updated")
    XCTAssertEqual(app.publicAccess.blocked, [blocked])
    XCTAssertNil(app.discoverError)
    XCTAssertTrue(app.discover.isEmpty)
    XCTAssertFalse(app.loadingDiscover)
  }
}

extension WorkspaceRefreshTests {
  func testOwnerDownloadStoresOnlyPreviewSizesAndCanBeRemovedWhileOffline() async throws {
    let state = workspaceWithPhotos(remote: true)
    let bytes = Data("RIFF1234WEBPstripped".utf8)
    let voyage = state.voyages[0]
    let photo = state.photos[0]
    let manifest = try downloadManifest(
      account: state.account.id,
      voyage: XCTUnwrap(voyage.serverId),
      photo: XCTUnwrap(photo.serverId),
      bytes: bytes,
      revision: "7"
    )
    let page = HTTPResponse(status: 200, body: manifest)
    let image = HTTPResponse(
      status: 200,
      headers: ["x-pinvoyager-retention": "owner_offline_copy_v1"],
      body: bytes
    )
    let app = try await model(state, replies: [page, image, image, page])
    app.network = .offline
    await app.downloadOwnerCopy(voyage.id)
    XCTAssertNotNil(app.error)
    app.error = nil
    app.network = .wifi(constrained: false)
    await app.downloadOwnerCopy(voyage.id)
    XCTAssertNil(app.error)
    XCTAssertTrue(app.downloadingVoyages.isEmpty)
    let saved = try XCTUnwrap(app.workspace?.photos.first { $0.id == photo.id })
    let copy = try XCTUnwrap(saved.offlineCopy)
    XCTAssertEqual(Set(copy.variants.keys), ["thumb", "display"])
    let vault = try XCTUnwrap(app.vault)
    for path in copy.variants.values {
      let data = try await vault.read(path, accountId: state.account.id)
      XCTAssertEqual(data, bytes)
    }
    app.network = .offline
    await app.removeOwnerCopy(voyage.id)
    XCTAssertNil(app.error)
    let remaining = try XCTUnwrap(app.workspace?.photos.first { $0.id == photo.id })
    XCTAssertNil(remaining.offlineCopy)
    XCTAssertEqual(remaining.source, photo.source)
    for path in copy.variants.values {
      let url = try await vault.url(path, accountId: state.account.id)
      XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
  }

  func testDiscardCancelsTransfersBetweenTombstoningAndFileRemoval() async throws {
    let state = workspaceWithPhotos()
    let app = try await model(state, replies: [])
    let store = app.store
    let vault = try XCTUnwrap(app.vault)
    let path = try XCTUnwrap(state.photos[0].source?.relativePath)
    let id = state.account.id
    try await vault.write(Data([1]), relativePath: path, accountId: id)
    var canceled = false
    app.cancelIneligibleTransfers = { account in
      XCTAssertEqual(account, id)
      let saved = try? await store.read(accountId: account)
      XCTAssertEqual(saved?.voyages.first?.deleted, true)
      let data = try? await vault.read(path, accountId: account)
      XCTAssertEqual(data, Data([1]))
      canceled = true
    }
    let discard = try XCTUnwrap(app.localDiscard)
    try await discard.deleteLocalOnly(accountId: id, voyageId: state.voyages[0].id)
    XCTAssertTrue(canceled)
    await app.reloadWorkspace()
    XCTAssertTrue(app.localVoyages.isEmpty)
    let file = try await vault.url(path, accountId: id)
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
  }

  func testOpenWorkingCopyIsPreservedWhenOwnerMetadataIsRefreshed() async throws {
    let raw = try fixture("voyage_detail")
    let remote = try APIJSON.decoder().decode(RemoteVoyage.self, from: raw)
    var state = Workspace(
      account: LocalAccount(profile: UserProfile(id: remote.ownerId, displayName: "alice"))
    )
    var local = LocalVoyage(
      ownerId: remote.ownerId,
      fields: VoyageFields(title: "Local", description: "Before")
    )
    local.revision = "6"
    local.serverId = remote.id
    state.voyages = [local]
    let draft = VoyageFields(title: "Draft", description: "In progress")
    state.workingCopies = [VoyageWorkingCopy(voyage: local, fields: draft)]
    let app = try await model(
      state,
      replies: [
        HTTPResponse(status: 200, body: raw),
        HTTPResponse(status: 200, body: try fixture("photo_list")),
      ]
    )
    await app.refreshVoyage(local.id)
    XCTAssertNil(app.error)
    XCTAssertEqual(app.workspace?.workingCopies.first?.fields, draft)
    XCTAssertEqual(app.workspace?.voyages.first?.fields, local.fields)
    XCTAssertEqual(app.workspace?.voyages.first?.revision, "6")
    XCTAssertEqual(app.workspace?.photos.count, remote.photos.count)
  }
}
