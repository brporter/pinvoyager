import PinVoyagerData
import PinVoyagerDomain
import UIKit
import XCTest

@testable import PinVoyager

@MainActor
final class StorageViewsTests: XCTestCase {
  func testExportPreviewAndArchiveUseOnlyTheSelectedVoyage() async throws {
    let state = workspaceWithPhotos()
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let vault = try FileVault(root: directory)
    let app = try await makeSettingsApp(state, vault: vault)
    let photo = state.photos[0]
    let path = try XCTUnwrap(photo.source?.relativePath)
    try await vault.write(
      Data(repeating: 7, count: 10),
      relativePath: path,
      accountId: state.account.id
    )
    let export = VoyageExport()
    await export.load(model: app, voyageId: photo.voyageId)
    XCTAssertEqual(export.preview?.includedFiles, 1)
    XCTAssertEqual(export.preview?.byteCount, 10)
    XCTAssertEqual(export.preview?.missingOriginals.count, 2)
    await export.prepare(model: app, voyageId: photo.voyageId)
    let archive = try XCTUnwrap(export.archive)
    defer { try? FileManager.default.removeItem(at: archive.deletingLastPathComponent()) }
    XCTAssertFalse(export.preparing)
    XCTAssertEqual(archive.pathExtension, "zip")
    XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
    XCTAssertNil(app.error)
  }

  func testMissingVoyageAndLockedAccountDoNotProduceExports() async throws {
    var state = workspaceWithPhotos()
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let app = try await makeSettingsApp(state, vault: FileVault(root: directory))
    let export = VoyageExport()
    await export.load(model: app, voyageId: UUID())
    XCTAssertEqual(app.error, WorkspaceError.missingVoyage.localizedDescription)
    state.account.access = .locked
    app.workspace = state
    await export.prepare(model: app, voyageId: state.voyages[0].id)
    XCTAssertEqual(app.error, WorkspaceError.locked.localizedDescription)
    XCTAssertFalse(export.preparing)
    XCTAssertNil(export.archive)
    app.workspace = nil
    app.error = nil
    await export.load(model: app, voyageId: UUID())
    await export.prepare(model: app, voyageId: UUID())
    XCTAssertNil(export.preview)
    XCTAssertNil(app.error)
  }

  func testExportPickerReturnsOnlyFirstDestinationAndSignalsCancellation() throws {
    let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".zip")
    try Data("draft".utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    var results: [URL?] = []
    let coordinator = ExportFilesPicker(url: url) { results.append($0) }.makeCoordinator()
    let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    coordinator.documentPicker(picker, didPickDocumentsAt: [url, URL.temporaryDirectory])
    coordinator.documentPicker(picker, didPickDocumentsAt: [])
    coordinator.documentPickerWasCancelled(picker)
    XCTAssertEqual(results, [url, nil, nil])
  }
}
