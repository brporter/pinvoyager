import MapKit
import PinVoyagerData
import PinVoyagerDomain
import SwiftUI
import XCTest

@testable import PinVoyager

private struct ImportedFile: PhotoAcquiring {
  let filename: String
  let file: URL

  func acquire() throws -> URL { try SelectedPhotoFile.copy(file).url }
}

@MainActor
final class VoyagePhotoActionTests: XCTestCase {
  func testArrangementAppendsNewArrivalsAndCommitsTheVisibleOrder() async throws {
    let state = workspaceWithPhotos(remote: true)
    let app = try await makeSettingsApp(state)
    let voyage = state.voyages[0]
    let ids = state.photos.map(\.id)
    let management = PhotoManagement()
    management.reconcile(Array(ids.prefix(2)))
    management.reordering = true
    management.move(IndexSet(integer: 1), to: 0)
    management.reconcile(ids)
    let expected = [ids[1], ids[0], ids[2]]
    XCTAssertEqual(management.arrangement.ids, expected)
    var canceled: [UUID] = []
    app.cancelIneligibleTransfers = { canceled.append($0) }
    await management.saveOrder(voyage, model: app)
    XCTAssertNil(management.error)
    XCTAssertFalse(management.saving)
    XCTAssertFalse(management.reordering)
    XCTAssertEqual(canceled, [voyage.ownerId])
    XCTAssertEqual(app.workspace?.photos(for: voyage.id).map(\.id), expected)
    let saved = try await app.store.read(accountId: voyage.ownerId)
    XCTAssertEqual(saved.photos(for: voyage.id).map(\.id), expected)
  }

  func testRemovalAndUndoAreScopedToTheSelectedPhotosAndAccount() async throws {
    let state = workspaceWithPhotos(remote: true)
    let app = try await makeSettingsApp(state)
    let voyage = state.voyages[0]
    let ids = state.photos.map(\.id)
    let management = PhotoManagement()
    management.selecting = true
    management.reconcile(ids)
    management.arrangement.toggleSelection(ids[0])
    management.arrangement.toggleSelection(ids[1])
    app.activeAccountId = UUID()
    await management.removeSelected(voyage, model: app)
    XCTAssertTrue(management.removed.isEmpty)
    app.activeAccountId = voyage.ownerId
    await management.removeSelected(voyage, model: app)
    XCTAssertNil(management.error)
    XCTAssertEqual(management.removed, Set(ids.prefix(2)))
    XCTAssertEqual(app.workspace?.photos(for: voyage.id).map(\.id), [ids[2]])
    XCTAssertTrue(app.workspace?.canUndoPhotoRemoval(management.removed) == true)
    await management.undoRemoval(voyage, model: app)
    XCTAssertTrue(management.removed.isEmpty)
    XCTAssertEqual(app.workspace?.photos(for: voyage.id).count, 3)
    try await app.repository.lock(accountId: voyage.ownerId)
    await management.removeSelected(voyage, model: app)
    XCTAssertNotNil(management.error)
    XCTAssertFalse(management.saving)
    XCTAssertTrue(management.removed.isEmpty)
  }

  func testPickerCopiesSurviveProviderCleanupAndCellularConsentIsPerBatch() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let state = workspaceWithPhotos()
    let app = try await makeSettingsApp(state, vault: FileVault(root: root))
    let file = root.appendingPathComponent("camera.jpg")
    let bytes = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).jpegData(
      withCompressionQuality: 0.9
    ) { $0.fill(CGRect(x: 0, y: 0, width: 32, height: 32)) }
    try bytes.write(to: file)
    let voyage = state.voyages[0]
    let batch = VoyagePhotoImport()
    batch.cellularException = true
    let accepted = await batch.importSelection(
      [ImportedFile(filename: "new.jpg", file: file)],
      voyage: voyage,
      model: app
    )
    XCTAssertTrue(accepted)
    XCTAssertFalse(batch.cellularException)
    XCTAssertTrue(batch.presentation?.failures.isEmpty == true)
    let picked = try XCTUnwrap(app.workspace?.photos.first { $0.filename == "new.jpg" })
    XCTAssertEqual(picked.cellularException, true)
    XCTAssertNotNil(picked.source)
    try await PhotoImportActions(batch: batch, voyage: voyage, model: app).usePhoto(file)
    let captured = try XCTUnwrap(app.workspace?.photos.first { $0.filename == "camera.jpg" })
    XCTAssertNotEqual(captured.cellularException, true)
    XCTAssertNotNil(captured.source)
    app.activeAccountId = UUID()
    let refused = await batch.importSelection(
      [ImportedFile(filename: "wrong.jpg", file: file)],
      voyage: voyage,
      model: app
    )
    XCTAssertFalse(refused)
    do {
      try await PhotoImportActions(batch: batch, voyage: voyage, model: app).usePhoto(file)
      XCTFail("An import must not follow the user into another account")
    } catch WorkspaceError.locked {}
    let persisted = try await app.store.read(accountId: voyage.ownerId)
    XCTAssertEqual(persisted.photos.count, state.photos.count + 2)
  }

  func testMapFitAccountsForUncertaintyAndFocusUsesOnlyTheSelectedPhoto() throws {
    let id = UUID()
    let coordinate = Coordinate(latitude: 62, longitude: 12, precisionM: 5_000)
    let pin = MapPhotoPin(id: id, coordinate: coordinate)
    let map = VoyageMapView(pins: [pin], selectedPhotoId: id) { _ in XCTFail("Unexpected selection")
    }
    let region = try XCTUnwrap(map.fittedRegion)
    XCTAssertEqual(region.center.latitude, coordinate.latitude, accuracy: 0.0001)
    XCTAssertGreaterThan(region.span.latitudeDelta, 0.2)
    XCTAssertGreaterThan(region.span.longitudeDelta, region.span.latitudeDelta)
    let focus = try XCTUnwrap(map.selectedRegion)
    XCTAssertEqual(focus.center.longitude, 12)
    XCTAssertEqual(focus.span.latitudeDelta, 0.05)
    let empty = VoyageMapView(pins: [], selectedPhotoId: id) { _ in }
    XCTAssertNil(empty.selectedRegion)
    XCTAssertNil(empty.fittedRegion)
    let other = VoyageMapView(pins: [pin], selectedPhotoId: UUID()) { _ in }
    XCTAssertNil(other.selectedRegion)
  }
}
