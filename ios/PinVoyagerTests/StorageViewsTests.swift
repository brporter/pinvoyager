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

extension StorageViewsTests {
  func testExportButtonPreparesArchiveAndCancelingFilesKeepsItAvailable() async throws {
    var state = workspaceWithPhotos()
    state.photos = []
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let app = try await makeSettingsApp(state, vault: FileVault(root: root))
    let export = VoyageExport()
    let buttons = FeatureButtons()
    let window = try hostFeature(
      ExportVoyageView(voyageId: state.voyages[0].id, export: export).buttonStyle(
        FeatureButtons.Style(buttons: buttons)
      ),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await awaitFeature { export.preview != nil }
    XCTAssertEqual(export.preview?.includedFiles, 0)
    try await buttons.pressLast()
    try await awaitFeature { export.archive != nil }
    let archive = try XCTUnwrap(export.archive)
    defer { try? FileManager.default.removeItem(at: archive.deletingLastPathComponent()) }
    let host = try XCTUnwrap(window.rootViewController)
    export.savingToFiles = true
    func picker(in parent: UIViewController?) -> UIDocumentPickerViewController? {
      guard let parent else { return nil }
      if let picker = parent as? UIDocumentPickerViewController { return picker }
      for child in parent.children {
        if let picker = picker(in: child) { return picker }
      }
      return nil
    }
    try await awaitFeature {
      host.presentedViewController?.isBeingPresented == false
        && picker(in: host.presentedViewController) != nil
    }
    let controller = try XCTUnwrap(picker(in: host.presentedViewController))
    let delegate = try XCTUnwrap(controller.delegate)
    delegate.documentPickerWasCancelled?(controller)
    try await awaitFeature { !export.savingToFiles && host.presentedViewController == nil }
    XCTAssertEqual(export.archive, archive)
    XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
    XCTAssertNil(app.error)
  }

  func testUnavailableDownloadDoesNotRemoveOriginalsOrStartTransfers() async throws {
    let state = workspaceWithPhotos(remote: true)
    let app = try await makeSettingsApp(state)
    app.network = .wifi(constrained: false)
    let buttons = FeatureButtons()
    let view = ManageDownloadsView().buttonStyle(FeatureButtons.Style(buttons: buttons))
    let window = try hostFeature(view, app: app, router: SceneRouter())
    defer { window.isHidden = true }
    try await buttons.pressLast()
    try await awaitFeature { app.error != nil }
    XCTAssertEqual(app.error, "Connect and sign in before downloading a website copy.")
    XCTAssertTrue(app.downloadingVoyages.isEmpty)
    XCTAssertEqual(app.workspace?.photos.compactMap(\.source).count, state.photos.count)
  }

  func testGuestStoragePreferenceDoesNotChangeAnyAccountPolicy() async throws {
    let state = unlockedWorkspace()
    let app = try await makeSettingsApp(state)
    app.activeAccountId = nil
    app.workspace = nil
    let storage = StorageSettingsPresentation()
    let binding = storage.keepOriginals(model: app)
    XCTAssertTrue(binding.wrappedValue)
    binding.wrappedValue = false
    XCTAssertTrue(storage.confirmCleanup)
    await storage.removeOriginals(model: app)
    XCTAssertFalse(binding.wrappedValue)
    let saved = try await app.store.read(accountId: state.account.id)
    XCTAssertTrue(saved.policy.keepOriginals)
    let buttons = FeatureButtons()
    let view = Form { StorageSettingsSections() }.buttonStyle(
      FeatureButtons.Style(buttons: buttons)
    )
    let window = try hostFeature(view, app: app, router: SceneRouter())
    defer { window.isHidden = true }
    try await buttons.pressLast()
    XCTAssertFalse(binding.wrappedValue)
    XCTAssertNil(app.error)
  }

  func testExportChoiceShowsMultipleDraftsWithoutReorderingStoredVoyages() async throws {
    var state = workspaceWithPhotos()
    state.voyages.append(
      LocalVoyage(ownerId: state.account.id, fields: VoyageFields(title: "April", description: nil))
    )
    let app = try await makeSettingsApp(state)
    let window = try hostFeature(ExportVoyagePickerView(), app: app, router: SceneRouter())
    defer { window.isHidden = true }
    XCTAssertEqual(app.workspace?.voyages.map(\.id), state.voyages.map(\.id))
    XCTAssertNil(app.error)
  }
}
