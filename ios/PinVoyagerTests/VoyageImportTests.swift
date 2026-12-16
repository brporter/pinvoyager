import CoreTransferable
import PhotosUI
import PinVoyagerData
import PinVoyagerDomain
import SwiftUI
import UniformTypeIdentifiers
import XCTest

@testable import PinVoyager

@MainActor
final class VoyageImportTests: XCTestCase {
  func testPickerCopiesFilesBeforeTheProviderRemovesItsTemporaryURL() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("original.jpg")
    let bytes = Data([0xff, 0xd8, 0xff, 0xd9])
    try bytes.write(to: url)
    let provider = NSItemProvider()
    provider.registerFileRepresentation(
      forTypeIdentifier: UTType.jpeg.identifier,
      fileOptions: [],
      visibility: .all
    ) { completion in
      completion(url, false, nil)
      return nil
    }
    let file: SelectedPhotoFile = try await withCheckedThrowingContinuation { continuation in
      _ = provider.loadTransferable(type: SelectedPhotoFile.self) { result in
        continuation.resume(with: result)
      }
    }
    defer { try? FileManager.default.removeItem(at: file.url) }
    try FileManager.default.removeItem(at: url)
    let source = PickerPhotoSource(filename: "Photo 1") { file }
    let copied = try await source.acquire()
    XCTAssertNotEqual(copied, url)
    XCTAssertEqual(try Data(contentsOf: copied), bytes)
    let unavailable = PickerPhotoSource(filename: "Photo 2") { nil }
    do {
      _ = try await unavailable.acquire()
      XCTFail("An empty picker result cannot be saved")
    } catch FileVaultError.missingSource {}
  }

  func testUnavailablePickerSelectionsStayInOrderAndClearForRetry() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let state = workspaceWithPhotos()
    let app = try await makeSettingsApp(state, vault: FileVault(root: root))
    let voyage = state.voyages[0]
    let batch = VoyagePhotoImport()
    let actions = PhotoImportActions(batch: batch, voyage: voyage, model: app)
    let items = [
      PhotosPickerItem(itemIdentifier: UUID().uuidString),
      PhotosPickerItem(itemIdentifier: UUID().uuidString),
    ]
    batch.selection = items
    actions.selectionChanged([], items)
    try await awaitFeature { batch.selection.isEmpty }
    actions.selectionChanged(items, [])
    let saved = try await app.store.read(accountId: state.account.id)
    let failed = saved.photos(for: voyage.id).filter { $0.transfer == .needsSource }
    XCTAssertEqual(failed.map(\.filename), ["Photo 1", "Photo 2"])
    XCTAssertEqual(batch.presentation?.failures.count, 2)
    XCTAssertEqual(batch.presentation?.preparing, false)
  }
}
