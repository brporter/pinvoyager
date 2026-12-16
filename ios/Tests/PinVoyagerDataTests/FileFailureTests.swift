import Foundation
import ImageIO
import PinVoyagerDomain
import Testing

@testable import PinVoyagerData

@Test
func capacityReservesSpaceForBothCopiesAndMissingPropertiesStayConservative() throws {
  let missing = URLResourceValues()
  let file = URL(fileURLWithPath: "/example")
  let item = TemporaryImageCache.entry(file, values: missing)
  #expect(item.size == 0)
  #expect(item.date == .distantPast)
  #expect(throws: FileVaultError.unsupportedFormat) { try FileVault.mediaType(nil) }
  let reserve: Int64 = 100 * 1024 * 1024
  try FileVault.checkCapacity(for: 20, available: nil)
  try FileVault.checkCapacity(for: 20, available: reserve + 40)
  #expect(throws: FileVaultError.insufficientSpace) {
    try FileVault.checkCapacity(for: 20, available: reserve + 39)
  }
}

@Test
func copyKeepsTheCaptureDateAndRemovesIncompleteOutputs() async throws {
  let dir = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: dir) }
  let file = dir.appendingPathComponent("partial.jpg")
  let preparer = PhotoPreparer(vault: try FileVault(root: dir))
  for size in [31, 4097] {
    await #expect(throws: ValidationError.self) {
      try await preparer.smallerCopy(file, maxDimension: size)
    }
  }
  let when = "2025:04:01 12:00:00"
  let meta = PhotoPreparer.copyMetadata([
    kCGImagePropertyExifDictionary: [
      kCGImagePropertyExifDateTimeOriginal: when, kCGImagePropertyExifUserComment: "private",
    ]
  ])
  let exif = try #require(meta[kCGImagePropertyExifDictionary] as? [CFString: String])
  #expect(exif.count == 1)
  #expect(exif[kCGImagePropertyExifDateTimeOriginal] == when)
  #expect(PhotoPreparer.copyMetadata(nil)[kCGImagePropertyExifDictionary] == nil)
  try Data([1, 2]).write(to: file)
  #expect(throws: FileVaultError.unsupportedFormat) {
    try PhotoPreparer.finishCopy(file, finalized: false)
  }
  #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test
func corruptCacheAndFailedMultipartWritesDoNotLeavePartialFiles() async throws {
  let dir = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: dir) }
  let cache = try TemporaryImageCache(directory: dir)
  try await cache.store(Data([1]), etag: "v1", key: "example")
  let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
  let cached = try #require(files.first { $0.pathExtension == "cache" })
  try Data([255]).write(to: cached)
  #expect(try await cache.lookup("example") == nil)
  #expect(!FileManager.default.fileExists(atPath: cached.path))
  let file = dir.appendingPathComponent("upload.jpg")
  let body = dir.appendingPathComponent("body")
  try Data([1]).write(to: file)
  try Data([2]).write(to: body)
  #expect(throws: (any Error).self) {
    try MultipartBody.write(
      source: file,
      destination: body,
      mediaType: "image/jpeg",
      boundary: "example",
      maxBytes: 1000
    )
  }
  #expect(try Data(contentsOf: body) == Data([2]))
  #expect(!FileManager.default.fileExists(atPath: body.appendingPathExtension("part").path))
}

func transferFor(_ operation: OutboxOperation) -> BackgroundTransfer {
  BackgroundTransfer(
    operationId: operation.id,
    generation: operation.generation,
    sessionIdentifier: "local",
    bodyPath: "bodies/\(operation.id)",
    byteCount: 5
  )
}

@Test
func aVoyageExportAndDiscardOnlyAffectItsOwnWork() async throws {
  let dir = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: dir) }
  let vault = try FileVault(root: dir)
  var state = workspaceWithPhotos()
  let account = state.account.id
  let first = state.voyages[0]
  let second = LocalVoyage(
    ownerId: account,
    fields: VoyageFields(title: "Second", description: "Keep")
  )
  state.voyages.append(second)
  state.conflictReviews = []
  for voyage in state.voyages {
    let op = OutboxOperation(
      accountId: account,
      generation: 0,
      voyageId: voyage.id,
      kind: .create(voyage.fields)
    )
    state.operations.append(op)
    state.workingCopies.append(VoyageWorkingCopy(voyage: voyage, fields: voyage.fields))
    state.conflictReviews?.append(
      ConflictReview(
        voyageId: voyage.id,
        generation: 0,
        mine: voyage.fields,
        website: voyage.fields,
        revision: "1",
        published: false,
        websitePhotos: []
      )
    )
    let transfer = transferFor(op)
    state.transfers.append(transfer)
    try await vault.write(Data("local".utf8), relativePath: transfer.bodyPath, accountId: account)
  }
  var exportable = state
  exportable.publicationIntents = [
    try PublicationIntent.review(voyage: first, photos: state.photos, at: Date())
  ]
  let output = try await vault.export(
    exportable,
    voyageId: first.id,
    destination: dir.appendingPathComponent("export")
  )
  let exported = try JSONDecoder().decode(
    Workspace.self,
    from: Data(contentsOf: output.appendingPathComponent("workspace.json"))
  )
  #expect(exported.transfers == [state.transfers[0]])
  #expect(exported.operations == [state.operations[0]])
  #expect(exported.publicationIntents.count == 1)
  #expect(exported.workingCopies.map(\.voyageId) == [first.id])
  let store = try CoreDataWorkspaceStore(url: nil)
  try await store.insert(state)
  let discard = LocalDiscardService(store: store, vault: vault) { _ in }
  try await discard.finishPendingRemovals(accountId: account)
  try await discard.deleteLocalOnly(accountId: account, voyageId: first.id)
  let saved = try await store.read(accountId: account)
  #expect(saved.transfers == [state.transfers[1]])
  #expect(saved.workingCopies.map(\.voyageId) == [second.id])
  #expect(saved.conflictReviews?.map(\.voyageId) == [second.id])
  #expect(
    try await vault.read(state.transfers[1].bodyPath, accountId: account) == Data("local".utf8)
  )
  let removed = try await vault.url(state.transfers[0].bodyPath, accountId: account)
  #expect(!FileManager.default.fileExists(atPath: removed.path))
}
