import Foundation
import PinVoyagerDomain
import Testing

@testable import PinVoyagerData

// Simulate signing out between a snapshot read and the transaction that uses it.
private struct LockBeforeWrite: WorkspaceStore {
  let base: any WorkspaceStore
  func insert(_ workspace: Workspace) async throws { try await base.insert(workspace) }
  func remove(accountId: UUID) async throws { try await base.remove(accountId: accountId) }
  func accountIds() async throws -> [UUID] { try await base.accountIds() }
  func read(accountId: UUID) async throws -> Workspace { try await base.read(accountId: accountId) }
  func update(
    accountId: UUID,
    _ change: @escaping @Sendable (inout Workspace) throws -> Void
  ) async throws {
    try await base.update(accountId: accountId) { $0.account.access = .locked }
    try await base.update(accountId: accountId, change)
  }
}

@Test
func draftRecoveryReleasesVerifiedCopiesIfTheAccountLocksDuringRecovery() async throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let vault = try FileVault(root: directory)
  let store = try CoreDataWorkspaceStore(url: nil)
  var state = workspaceWithPhotos()
  let account = state.account.id
  let voyage = state.voyages[0].id
  let input = Fixtures.directory("images").appendingPathComponent("quadrants-rgb.heic")
  state.photos[0].source = try await vault.importFile(
    input,
    accountId: account,
    photoId: state.photos[0].id,
    maxBytes: 25000000
  )
  let path = try #require(state.photos[1].source?.relativePath)
  let folder = try await vault.url(path, accountId: account)
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  try await store.insert(state)
  let recovery = DraftRecoveryService(store: LockBeforeWrite(base: store), vault: vault)
  await #expect(throws: WorkspaceError.missingVoyage) {
    try await recovery.recover(accountId: account, voyageId: UUID())
  }
  let originals = folder.deletingLastPathComponent()
  let before = try FileManager.default.contentsOfDirectory(atPath: originals.path).sorted()
  await #expect(throws: WorkspaceError.locked) {
    try await recovery.recover(accountId: account, voyageId: voyage)
  }
  #expect(try FileManager.default.contentsOfDirectory(atPath: originals.path).sorted() == before)
  #expect(try await store.read(accountId: account).voyages.count == 1)
}

@Test
func aLockDuringImportRecoveryLeavesThePendingPhotoUntouched() async throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let vault = try FileVault(root: directory)
  var state = workspaceWithPhotos()
  let account = state.account.id
  let pending = LocalPhoto(voyageId: state.voyages[0].id, filename: "pending")
  state.photos = [pending]
  state.photos[0].transfer = .acquiring
  let store = try CoreDataWorkspaceStore(url: nil)
  try await store.insert(state)
  let input = Fixtures.directory("images").appendingPathComponent("quadrants-rgb.heic")
  _ = try await vault.importFile(input, accountId: account, photoId: pending.id, maxBytes: 25000000)
  let recovery = ImportRecovery(store: LockBeforeWrite(base: store), vault: vault)
  try await recovery.recover(accountId: account, maxBytes: 25000000)
  let saved = try await store.read(accountId: account)
  #expect(saved.account.access == .locked)
  #expect(saved.photos == state.photos)
  #expect(saved.operations.isEmpty)
}

@Test
func clearingAbsentDownloadsDoesNotRemoveImportedOriginals() async throws {
  let dir = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: dir) }
  let state = workspaceWithPhotos(remote: true)
  let account = state.account.id
  let base = try CoreDataWorkspaceStore(url: nil)
  try await base.insert(state)
  let vault = try FileVault(root: dir)
  let storage = StorageManager(store: LockBeforeWrite(base: base), vault: vault)
  #expect(try await storage.breakdown(accountId: account).offlineVoyages == 0)
  let downloads = OwnerDownloads(
    client: APIClient(
      origin: try testOrigin(),
      transport: StubHTTP([]),
      credentials: TestCredentials()
    ),
    store: base,
    vault: vault
  )
  try await downloads.remove(accountId: account, voyageId: state.voyages[0].id)
  await #expect(throws: WorkspaceError.locked) {
    try await storage.removeUploadedOriginals(accountId: account)
  }
  let saved = try await base.read(accountId: account)
  #expect(saved.photos.allSatisfy { $0.source != nil })
}

@Test
func transferRestorationCancelsStaleTasksButLeavesUnrelatedSessionsAlone() async throws {
  var state = workspaceWithPhotos(remote: true)
  let account = state.account.id
  let photo = state.photos[0]
  var operation = OutboxOperation(
    accountId: account,
    generation: 0,
    voyageId: photo.voyageId,
    kind: .upload(photoId: photo.id, publicConsent: false)
  )
  operation.request = MutationRequest(method: "POST", path: "/example")
  operation.state = .submitted
  state.operations = [operation]
  let driver = StubTransferDriver()
  let descriptor = TransferDescriptor(accountId: account, generation: 0, operationId: operation.id)
  let other = TransferDescriptor(accountId: UUID(), generation: 0, operationId: operation.id)
  await driver.addActive(SystemTransfer(id: 1, descriptor: descriptor))
  await driver.addActive(SystemTransfer(id: 2, descriptor: other))
  state.transfers = [
    BackgroundTransfer(
      operationId: operation.id,
      generation: 0,
      sessionIdentifier: descriptor.sessionIdentifier,
      bodyPath: "body",
      byteCount: 1
    )
  ]
  let base = try CoreDataWorkspaceStore(url: nil)
  try await base.insert(state)
  let credentials = TestCredentials()
  await credentials.save(SessionCredential(accountId: account, token: "local"))
  let recovery = BackgroundTransferRecovery(
    store: LockBeforeWrite(base: base),
    credentials: credentials,
    driver: driver
  )
  try await recovery.restore()
  #expect(await driver.resumed.isEmpty)
  #expect(await driver.active.map(\.id) == [2])
  try await base.update(accountId: account) { workspace in
    workspace.transfers = [
      BackgroundTransfer(
        operationId: other.operationId,
        generation: 0,
        sessionIdentifier: other.sessionIdentifier,
        bodyPath: "body",
        byteCount: 1
      )
    ]
  }
  await recovery.cancel(operation: operation)
  #expect(await driver.active.map(\.id) == [2])
}
