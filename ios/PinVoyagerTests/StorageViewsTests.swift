import PinVoyagerData
import PinVoyagerDomain
import SwiftUI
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

extension StorageViewsTests {
  func testCleanupRequiresConfirmationAndNeverRemovesUnsyncedFiles() async throws {
    var state = workspaceWithPhotos()
    state.policy.keepOriginals = true
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let vault = try FileVault(root: root)
    for photo in state.photos {
      try await vault.write(
        Data(repeating: 3, count: 10),
        relativePath: try XCTUnwrap(photo.source?.relativePath),
        accountId: state.account.id
      )
    }
    let app = try await makeSettingsApp(state, vault: vault)
    let settings = StorageSettingsPresentation()
    let toggle = settings.keepOriginals(model: app)
    await settings.refresh(model: app)
    XCTAssertEqual(settings.usage.unsyncedPhotos, 30)
    settings.requestCleanup(changePreference: false)
    XCTAssertTrue(settings.confirmCleanup)
    await settings.removeOriginals(model: app)
    XCTAssertTrue(toggle.wrappedValue)
    XCTAssertEqual(settings.usage.unsyncedPhotos, 30)
    settings.confirmCleanup = false
    toggle.wrappedValue = false
    XCTAssertTrue(settings.confirmCleanup)
    XCTAssertTrue(toggle.wrappedValue)
    await settings.removeOriginals(model: app)
    XCTAssertFalse(toggle.wrappedValue)
    XCTAssertEqual(settings.usage.unsyncedPhotos, 30)
    toggle.wrappedValue = true
    try await awaitFeature { toggle.wrappedValue }
    await settings.clearCache(model: app)
    XCTAssertEqual(settings.usage.unsyncedPhotos, 30)
    XCTAssertNil(app.error)
    app.activeAccountId = nil
    app.workspace = nil
    await settings.refresh(model: app)
    XCTAssertEqual(settings.usage, StorageBreakdown())
  }

  func testLockedStorageDoesNotDisplayUsage() async throws {
    var state = workspaceWithPhotos()
    state.account.access = .locked
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let app = try await makeSettingsApp(state, vault: FileVault(root: root))
    let settings = StorageSettingsPresentation()
    await settings.refresh(model: app)
    XCTAssertEqual(settings.usage, StorageBreakdown())
    XCTAssertEqual(app.error, WorkspaceError.locked.localizedDescription)
  }

  func testOpeningExportShowsMissingOriginalsWithoutCreatingAnArchive() async throws {
    let state = workspaceWithPhotos()
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let app = try await makeSettingsApp(state, vault: FileVault(root: root))
    let export = VoyageExport()
    let window = try hostFeature(
      ExportVoyageView(voyageId: state.voyages[0].id, export: export),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await awaitFeature { export.preview != nil }
    window.layoutIfNeeded()
    XCTAssertEqual(export.preview?.missingOriginals.count, 3)
    XCTAssertEqual(export.preview?.includedFiles, 0)
    XCTAssertNil(export.archive)
    XCTAssertNil(app.error)
  }
}
