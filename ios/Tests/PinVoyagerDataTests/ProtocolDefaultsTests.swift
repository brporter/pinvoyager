import Foundation
import PinVoyagerDomain
import Security
import Testing

@testable import PinVoyagerData

private struct BasicRemote: SyncRemote {
  func supportsNativeSync() async throws -> Bool { true }
  func receipt(operationId: UUID) async throws -> OperationReceipt { .notSeen }
  func submit(_ request: MutationRequest, operationId: UUID) async throws -> OperationReceipt {
    .notSeen
  }
}

private struct BasicTransferDriver: TransferDriver {
  func tasks(sessionIdentifier: String) async -> [SystemTransfer] { [] }
  func createSuspended(
    sessionIdentifier: String,
    request: URLRequest,
    body: URL,
    descriptor: TransferDescriptor,
    policy: SyncPolicy
  ) async throws -> SystemTransfer { throw WorkspaceError.unsupportedProtocol }
  func resume(_ task: SystemTransfer, sessionIdentifier: String) async {}
  func cancel(sessionIdentifier: String) async {}
  func cancel(_ task: SystemTransfer, sessionIdentifier: String) async {}
}

private actor BasicUploads: UploadSubmitting {
  var canceled: [UUID] = []
  func submit(
    operation: OutboxOperation,
    request: MutationRequest,
    workspace: Workspace
  ) async throws {}
  func cancel(accountId: UUID) { canceled.append(accountId) }
}

@Test
func optionalRemoteFeaturesDoNotReportUnverifiedPublication() async throws {
  let id = UUID()
  let remote = BasicRemote()
  await #expect(throws: WorkspaceError.unsupportedProtocol) {
    try await remote.isPublished(voyageId: id)
  }
  #expect(try await remote.publicationStatus(voyageId: id, intentId: UUID()) == .inProgress)
  let uploads = BasicUploads()
  let coordinator = SyncCoordinator(
    store: try CoreDataWorkspaceStore(url: nil),
    remote: remote,
    uploads: uploads
  )
  let operation = OutboxOperation(
    accountId: id,
    generation: 1,
    voyageId: UUID(),
    kind: .deleteVoyage
  )
  await uploads.cancel(operation: operation)
  #expect(await uploads.canceled.isEmpty)
  await uploads.cancel(accountId: id, generation: 1)
  await coordinator.cancelTransfers(accountId: id)
  #expect(await uploads.canceled == [id, id])
  let driver = BasicTransferDriver()
  let descriptor = TransferDescriptor(accountId: id, generation: 1, operationId: operation.id)
  await driver.configure(sessionIdentifier: descriptor.sessionIdentifier, policy: SyncPolicy())
  await driver.discardCompletion(TransferCompletion(descriptor: descriptor))
  #expect(
    try await driver.pendingCompletions(sessionIdentifier: descriptor.sessionIdentifier).isEmpty
  )
}

@Test
func stableModelIdentifiersAndLegacyFeatureDetection() {
  let identity = LinkedIdentity(provider: "example", linkedAt: "today", lastSeenAt: "today")
  #expect(identity.id == "example")
  let photo = UUID()
  let cluster = DiscoveryCluster(
    photoId: photo,
    voyageId: UUID(),
    coordinate: Coordinate(latitude: 0, longitude: 0),
    count: 1,
    thumbnailUrl: "thumb",
    voyages: []
  )
  #expect(cluster.id == photo)
  let capabilities = ClientCapabilities(
    nativeAuthentication: nil,
    nativeAppleAuthentication: nil,
    nativeProtocolVersions: [1],
    providers: [],
    formats: [],
    maxUploadBytes: 1,
    maxOrderEntries: 1,
    maxManifestEntries: 1,
    ownerOfflineDownloads: false
  )
  #expect(capabilities.supportsNativeAuthentication)
  let response = HTTPResponse(
    status: 200,
    headers: ["Etag": "sample", "ETag": "sample"],
    body: Data()
  )
  #expect(response.headers == ["etag": "sample"])
  #expect(SynchronizationFailure(FileVaultError.invalidPath).disposition == .attention)
  #expect(SynchronizationFailure(OriginError.invalid).disposition == .attention)
}

@Test
func keychainRejectsUnknownItemClassesWithoutAnAccountLookup() {
  let backend = SystemKeychainBackend()
  let invalid = [kSecClass as String: "invalid-test-class"] as CFDictionary
  var result: CFTypeRef?
  #expect(backend.copy(invalid, result: &result) != errSecSuccess)
  #expect(backend.update(invalid, attributes: invalid) != errSecSuccess)
  #expect(backend.add(invalid) != errSecSuccess)
  #expect(backend.delete(invalid) != errSecSuccess)
}

@Test
func deletionRecordCanBeSavedAndRemoved() async throws {
  let store = KeychainDeletionRecoveryStore(backend: StubSecurity())
  let record = PendingAccountDeletion(
    id: UUID(),
    accountId: UUID(),
    statusCapability: "sample",
    status: .preparing,
    expiresAt: Date()
  )
  try await store.save(record)
  try await store.remove(accountId: record.accountId)
  #expect(try await store.read(accountId: record.accountId) == nil)
}

@Test
@MainActor
func defaultPollingSleepsStopOnCancellation() async {
  for observe in [true, false] {
    let task = Task { @MainActor in
      if observe {
        try await ForegroundPolling.observe(refresh: {
          withUnsafeCurrentTask { $0?.cancel() }; return 1
        })
      } else {
        try await ForegroundPolling.run(refresh: {
          withUnsafeCurrentTask { $0?.cancel() }; return true
        })
      }
    }
    await #expect(throws: CancellationError.self) { try await task.value }
  }
}

@Test
func requestNormalizationPreservesNullFieldsAndExplicitAttributes() throws {
  let headers = URLSessionTransport.headerFields(["1": "example", 1: "example"])
  #expect(headers == ["1": "example"])
  let attributes =
    KeychainRecords<PendingAccountDeletion>.insertionAttributes(
      query: ["key": "old"],
      attributes: ["key": "new"]
    ) as NSDictionary
  #expect(attributes["key"] as? String == "new")
  let state = workspaceWithPhotos(remote: true)
  let fields = VoyageFields(title: "title", description: nil)
  let operation = OutboxOperation(
    accountId: state.account.id,
    generation: 0,
    voyageId: state.voyages[0].id,
    kind: .edit(fields)
  )
  let edit = try RequestFactory.prepare(operation, workspace: state, now: Date())
  let raw = try #require(edit.body)
  let body = try #require(
    try JSONSerialization.jsonObject(with: raw) as? [String: Any]
  )
  #expect(body["description"] is NSNull)
  #expect(
    try RequestFactory.metadataDigest(fields)
      != RequestFactory.metadataDigest(VoyageFields(title: "title", description: ""))
  )
}

@Test
func accountLookupAndDeletionReceiptsUseAuthenticatedRequests() async throws {
  let credentials = TestCredentials()
  let fixture = try Data(contentsOf: Fixtures.directory("api").appendingPathComponent("me.json"))
  let transport = StubHTTP([
    HTTPResponse(status: 200, body: fixture),
    response(200, #"{"status":"deleted","revision":"3","previous_revision":"2"}"#),
    response(200, #"{"status":"applied","publication_status":"published"}"#),
  ])
  let client = APIClient(origin: try testOrigin(), transport: transport, credentials: credentials)
  let account = UUID()
  await #expect(throws: AuthenticationError.signInRequired) {
    try await client.image("/api/photos/\(UUID())/thumb", accountId: account)
  }
  await credentials.save(SessionCredential(accountId: account, token: "sample"))
  #expect(try await client.me(account).user.displayName == "fixture-owner")
  let remote = NativeSyncRemote(client: client, accountId: account)
  #expect(
    try await remote.receipt(operationId: UUID()) == .removed(revision: "3", previousRevision: "2")
  )
  await #expect(throws: WorkspaceError.malformedReceipt) {
    try await remote.receipt(operationId: UUID())
  }
  #expect(await transport.requests.count == 3)
}

@Test
func invalidPreferenceSuiteIsReported() {
  let prefs = UserDefaultsDevicePreferences(suiteName: "test")
  #expect(throws: CocoaError.self) { _ = try prefs.defaults(makeSuite: { _ in nil }) }
}
