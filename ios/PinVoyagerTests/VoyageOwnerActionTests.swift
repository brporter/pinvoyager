import PinVoyagerData
import PinVoyagerDomain
import XCTest

@testable import PinVoyager

@MainActor
final class VoyageOwnerActionTests: XCTestCase {
  func testPrivatePinsRetainCoordinatesAndClustersOpenInPhotoOrder() {
    var state = workspaceWithPhotos()
    state.voyages[0].fields.granularity = .km10
    let coordinate = Coordinate(latitude: 42.012, longitude: -73.598)
    state.photos[0].coordinate = coordinate
    state.photos[1].coordinate = coordinate
    let actions = VoyageOwnerActions()
    let pins = actions.pins(state.voyages[0], photos: state.photos, privateLocations: false)
    XCTAssertEqual(pins.map(\.id), state.photos.prefix(2).map(\.id))
    XCTAssertEqual(pins.first?.coordinate, Granularity.km10.apply(coordinate))
    let exact = actions.pins(state.voyages[0], photos: state.photos, privateLocations: true)
    XCTAssertEqual(exact.first?.coordinate, coordinate)
    actions.openCluster(pins.reversed().map(\.id), photos: state.photos)
    XCTAssertEqual(actions.galleryMembers, Set(pins.map(\.id)))
    XCTAssertEqual(actions.galleryAnchor, state.photos[0].id)
    XCTAssertEqual(actions.galleryPhoto?.id, state.photos[0].id)
    actions.open(state.photos[2])
    XCTAssertEqual(actions.galleryAnchor, state.photos[2].id)
    XCTAssertNil(actions.galleryMembers)
    actions.openCluster([UUID()], photos: state.photos)
    XCTAssertNil(actions.galleryAnchor)
    XCTAssertNil(actions.galleryPhoto)
  }

  func testPollingTracksOnlyPendingRemotePhotosAndArmedPublication() throws {
    var state = workspaceWithPhotos(remote: true)
    let voyage = state.voyages[0]
    let actions = VoyageOwnerActions()
    XCTAssertNil(actions.pollingState(voyage.id, workspace: state))
    state.photos[0].variant = .pending
    let snapshot = try XCTUnwrap(actions.pollingState(voyage.id, workspace: state))
    XCTAssertTrue(snapshot.contains("\(state.photos[0].id):pending"))
    XCTAssertNil(actions.pollingState(UUID(), workspace: state))
    state.photos[0].variant = .ready
    var intent = try PublicationIntent.review(voyage: voyage, photos: state.photos, at: Date())
    intent.serverId = UUID()
    intent.status = .processing
    state.publicationIntents = [intent]
    let processing = try XCTUnwrap(actions.pollingState(voyage.id, workspace: state))
    XCTAssertEqual(processing.last, "\(intent.id):processing")
    state.publicationIntents[0].status = .published
    XCTAssertNil(actions.pollingState(voyage.id, workspace: state))
  }

  func testPhotoRemovalCanBeUndoneUntilTheRequestIsSent() async throws {
    let state = workspaceWithPhotos(remote: true)
    let model = try await makeSettingsApp(state)
    let actions = VoyageOwnerActions()
    let photo = state.photos[0]
    await actions.remove(photo, model: model)
    XCTAssertEqual(actions.lastRemovedPhoto, photo.id)
    XCTAssertTrue(model.workspace?.canUndoPhotoRemoval([photo.id]) == true)
    await actions.undoRemoval(photo.id, model: model)
    XCTAssertNil(actions.lastRemovedPhoto)
    XCTAssertEqual(model.workspace?.photos(for: photo.voyageId).count, 3)
    XCTAssertNil(model.error)
  }

  func testPublicationRequiresConsentAndRemainsQueuedOffline() async throws {
    let state = workspaceWithPhotos(remote: true)
    let id = state.voyages[0].id
    let model = try await makeSettingsApp(state)
    XCTAssertNotNil(VoyageOwnerActions.validationMessage(id, workspace: nil))
    XCTAssertNil(VoyageOwnerActions.validationMessage(id, workspace: state))
    let declined = await VoyageOwnerActions.queue(id, accepted: false, model: model)
    XCTAssertFalse(declined)
    XCTAssertTrue(model.workspace?.publicationIntents.isEmpty == true)
    let queued = await VoyageOwnerActions.queue(id, accepted: true, model: model)
    XCTAssertTrue(queued)
    XCTAssertEqual(model.workspace?.publicationIntents.first?.status, .queued)
    XCTAssertEqual(model.workspace?.voyages.first?.confirmedPublished, false)
    let missing = await VoyageOwnerActions.queue(UUID(), accepted: true, model: model)
    XCTAssertFalse(missing)
    XCTAssertNotNil(model.error)
  }

  func testUnpublicationKeepsConfirmedVisibilityUntilTheServerAcknowledgesIt() async throws {
    var state = workspaceWithPhotos(remote: true)
    state.voyages[0].confirmedPublished = true
    let id = state.voyages[0].id
    XCTAssertNotNil(VoyageOwnerActions.validationMessage(id, workspace: state))
    let model = try await makeSettingsApp(state)
    await VoyageOwnerActions().unpublish(id, model: model)
    XCTAssertNil(model.error)
    XCTAssertTrue(model.workspace?.voyages.first?.confirmedPublished == true)
    XCTAssertTrue(
      model.workspace?.operations.contains {
        if case .unpublish = $0.kind { return $0.voyageId == id }
        return false
      } == true
    )
  }
}
