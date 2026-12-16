import Foundation
import PinVoyagerDomain
import Testing

@testable import PinVoyagerData

private struct FixturePhotoSource: PhotoAcquiring {
  let filename: String
  let fails: Bool

  func acquire() async throws -> URL {
    if fails { throw FileVaultError.missingSource }
    let file = Fixtures.directory("images").appendingPathComponent("quadrants-rgb.heic")
    let owned = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("heic")
    try FileManager.default.copyItem(at: file, to: owned)
    return owned
  }
}

@Test
func photoBatchKeepsEveryPlaceholderAndContinuesAfterProviderFailure() async throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let store = try CoreDataWorkspaceStore(url: nil)
  let state = workspaceWithPhotos()
  try await store.insert(state)
  let importer = PhotoImportService(store: store, vault: try FileVault(root: directory))
  let result = try await importer.importBatch(
    [
      FixturePhotoSource(filename: "First.heic", fails: false),
      FixturePhotoSource(filename: "From iCloud.heic", fails: true),
      FixturePhotoSource(filename: "Last.heic", fails: false),
    ],
    accountId: state.account.id,
    voyageId: state.voyages[0].id,
    maxBytes: 25_000_000
  )
  #expect(result.saved.count == 2)
  #expect(result.failed.count == 1)
  let saved = try await store.read(accountId: state.account.id)
  #expect(saved.photos.count == state.photos.count + 3)
  #expect(saved.operations.count == 2)
  #expect(saved.photos.first { $0.id == result.failed[0] }?.transfer == .needsSource)
  for id in result.saved {
    let photo = try #require(saved.photos.first { $0.id == id })
    #expect(photo.source != nil)
    #expect(photo.previewPath != nil)
    #expect(photo.transfer == .saved)
  }
}

@Test
func stoppingAnImportKeepsTheCurrentSavedPhotoAndMarksRemainingSources() async throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let store = try CoreDataWorkspaceStore(url: nil)
  let state = workspaceWithPhotos()
  try await store.insert(state)
  let importer = PhotoImportService(store: store, vault: try FileVault(root: directory))
  let result = try await importer.importBatch(
    (0..<3).map { FixturePhotoSource(filename: "Photo \($0)", fails: false) },
    accountId: state.account.id,
    voyageId: state.voyages[0].id,
    maxBytes: 25_000_000
  ) { event in
    if case .saved = event { await importer.cancel() }
  }
  #expect(result.saved.count == 1)
  #expect(result.failed.count == 2)
  let saved = try await store.read(accountId: state.account.id)
  #expect(saved.operations.count == 1)
  #expect(
    saved.photos.filter { result.failed.contains($0.id) }.allSatisfy { $0.transfer == .needsSource }
  )
}

@Test
func importBatchRequiresPublicConsentAndEnforcesItsSelectionLimitBeforeAcquisition()
  async throws
{
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let store = try CoreDataWorkspaceStore(url: nil)
  var state = workspaceWithPhotos(remote: true)
  state.voyages[0].confirmedPublished = true
  try await store.insert(state)
  let importer = PhotoImportService(store: store, vault: try FileVault(root: directory))
  let source = FixturePhotoSource(filename: "Public.heic", fails: false)
  await #expect(throws: ValidationError.self) {
    try await importer.importBatch(
      [source],
      accountId: state.account.id,
      voyageId: state.voyages[0].id,
      maxBytes: 25_000_000
    )
  }
  await #expect(throws: ValidationError.self) {
    try await importer.importBatch(
      Array(repeating: source, count: 101),
      accountId: state.account.id,
      voyageId: state.voyages[0].id,
      maxBytes: 25_000_000,
      publicConsent: true
    )
  }
  let result = try await importer.importBatch(
    [source],
    accountId: state.account.id,
    voyageId: state.voyages[0].id,
    maxBytes: 25_000_000,
    publicConsent: true
  )
  #expect(result.saved.count == 1)
  let saved = try await store.read(accountId: state.account.id)
  if case .upload(_, let consent) = try #require(saved.operations.first).kind {
    #expect(consent)
  } else {
    Issue.record("Expected a consented upload")
  }
}

@Test
func explicitSourceReplacementUsesFreshKeysAndKeepsTheOriginalUntilTheCopyIsDurable()
  async throws
{
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let store = try CoreDataWorkspaceStore(url: nil)
  let state = workspaceWithPhotos(remote: true)
  try await store.insert(state)
  let importer = PhotoImportService(store: store, vault: try FileVault(root: directory))
  await #expect(throws: FileVaultError.self) {
    try await importer.replace(
      FixturePhotoSource(filename: "Unavailable", fails: true),
      accountId: state.account.id,
      photoId: state.photos[0].id,
      maxBytes: 25_000_000
    )
  }
  #expect(
    try await store.read(accountId: state.account.id).photos.first { $0.id == state.photos[0].id }?
      .deleted == false
  )
  let replacement = try await importer.replace(
    FixturePhotoSource(filename: "Replacement.heic", fails: false),
    accountId: state.account.id,
    photoId: state.photos[0].id,
    maxBytes: 25_000_000
  )
  let saved = try await store.read(accountId: state.account.id)
  let newPhoto = try #require(saved.photos.first { $0.id == replacement })
  #expect(newPhoto.uploadKey != state.photos[0].uploadKey)
  #expect(newPhoto.source != nil)
  #expect(newPhoto.order == state.photos[0].order)
  #expect(saved.photos.first { $0.id == state.photos[0].id }?.deleted == true)
  #expect(saved.photos.first { $0.id == state.photos[0].id }?.source == state.photos[0].source)
  #expect(
    saved.operations.contains {
      if case .removePhoto(let id, _) = $0.kind { return id == state.photos[0].id }
      return false
    }
  )
  #expect(
    saved.operations.contains {
      if case .order = $0.kind { return true }
      return false
    }
  )
}

@Test
func directImportRetainsAFailedPlaceholderAndSavesAValidFile() async throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let store = try CoreDataWorkspaceStore(url: nil)
  let state = workspaceWithPhotos()
  let account = state.account.id
  let voyage = state.voyages[0].id
  try await store.insert(state)
  let importer = PhotoImportService(store: store, vault: try FileVault(root: directory))
  let missing = directory.appendingPathComponent("missing.jpg")
  await #expect(throws: (any Error).self) {
    try await importer.saveFile(missing, accountId: account, voyageId: voyage, maxBytes: 25_000_000)
  }
  let file = try await FixturePhotoSource(filename: "test.heic", fails: false).acquire()
  defer { try? FileManager.default.removeItem(at: file) }
  let id = try await importer.saveFile(
    file,
    accountId: account,
    voyageId: voyage,
    maxBytes: 25_000_000
  )
  let saved = try await store.read(accountId: account)
  #expect(saved.photos.filter { $0.transfer == .needsSource }.count == 1)
  #expect(saved.photos.first { $0.id == id }?.transfer == .saved)
  #expect(saved.operations.count == 1)
}

@Test
func staleOrOversizedImportsDoNotChangeTheQueue() async throws {
  let state = workspaceWithPhotos()
  let account = state.account.id
  let voyage = state.voyages[0].id
  let store = try CoreDataWorkspaceStore(url: nil)
  try await store.insert(state)
  let repository = LocalRepository(store: store)
  let stale = state.account.generation + 1
  await #expect(throws: ValidationError.self) {
    try await repository.beginImports(
      accountId: account,
      voyageId: voyage,
      filenames: Array(repeating: "photo.jpg", count: 101)
    )
  }
  await #expect(throws: WorkspaceError.locked) {
    try await repository.beginImports(
      accountId: account,
      voyageId: voyage,
      filenames: ["stale.jpg"],
      expectedGeneration: stale
    )
  }
  await #expect(throws: WorkspaceError.locked) {
    try await repository.beginReplacement(
      accountId: account,
      photoId: state.photos[0].id,
      filename: "stale.jpg",
      expectedGeneration: stale
    )
  }
  await #expect(throws: WorkspaceError.locked) {
    try await repository.addPhoto(
      accountId: account,
      photo: state.photos[0],
      expectedGeneration: stale
    )
  }
  let unchanged = try await store.read(accountId: account)
  #expect(unchanged.photos.count == state.photos.count)
  #expect(unchanged.photos(for: voyage) == state.photos(for: voyage))
  #expect(unchanged.operations.isEmpty)
}

@Test
func retryingAReplacementRequiresConsentAndRetainsTheOriginalUntilPrepared() async throws {
  var state = workspaceWithPhotos(remote: true)
  state.voyages[0].confirmedPublished = true
  let account = state.account.id
  let original = state.photos[0]
  let store = try CoreDataWorkspaceStore(url: nil)
  try await store.insert(state)
  let repository = LocalRepository(store: store)
  await #expect(throws: ValidationError.self) {
    try await repository.beginReplacement(
      accountId: account,
      photoId: original.id,
      filename: "private.jpg"
    )
  }
  let first = try await repository.beginReplacement(
    accountId: account,
    photoId: original.id,
    filename: "first.jpg",
    publicConsent: true
  )
  let retry = try await repository.beginReplacement(
    accountId: account,
    photoId: first,
    filename: "retry.jpg",
    publicConsent: true
  )
  let pending = try await store.read(accountId: account)
  #expect(pending.photos.first { $0.id == first }?.transfer == .removed)
  #expect(pending.photos.first { $0.id == original.id }?.deleted == false)
  var replacement = try #require(pending.photos.first { $0.id == retry })
  #expect(replacement.replacesPhotoId == original.id)
  replacement.source = original.source
  try await store.update(accountId: account) { current in
    let index = try #require(current.photos.firstIndex { $0.id == original.id })
    current.photos[index].deleted = true
  }
  await #expect(throws: FileVaultError.missingSource) {
    try await repository.beginReplacement(
      accountId: account,
      photoId: retry,
      filename: "lost.jpg",
      publicConsent: true
    )
  }
  await #expect(throws: ValidationError.self) {
    try await repository.addPhoto(accountId: account, photo: replacement, publicConsent: true)
  }
  #expect(try await store.read(accountId: account).operations.isEmpty)
}

@Test
func missingReplacementAndLargerDerivedPhotoKeepTheOriginal() async throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let vault = try FileVault(root: directory)
  let state = workspaceWithPhotos()
  let account = state.account.id
  let original = state.photos[0]
  let source = try #require(original.source)
  let fixture = Fixtures.directory("images").appendingPathComponent("quadrants-rgb.heic")
  try await vault.write(
    Data(contentsOf: fixture),
    relativePath: source.relativePath,
    accountId: account
  )
  let store = try CoreDataWorkspaceStore(url: nil)
  try await store.insert(state)
  let importer = PhotoImportService(store: store, vault: vault)
  await #expect(throws: FileVaultError.missingSource) {
    try await importer.replace(
      FixturePhotoSource(filename: "missing.jpg", fails: false),
      accountId: account,
      photoId: UUID(),
      maxBytes: 25000000
    )
  }
  // The recorded size is only 10 bytes. No JPEG can be a smaller replacement.
  await #expect(throws: ValidationError.self) {
    try await importer.makeSmallerCopy(
      accountId: account,
      photoId: original.id,
      maxBytes: 25000000,
      maxDimension: 32
    )
  }
  #expect(try await store.read(accountId: account).photos.count == state.photos.count)
  #expect(
    try await vault.read(source.relativePath, accountId: account) == Data(contentsOf: fixture)
  )
}
