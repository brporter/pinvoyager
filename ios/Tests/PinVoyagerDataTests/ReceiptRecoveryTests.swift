import Foundation
import PinVoyagerDomain
import Testing

@testable import PinVoyagerData

@Test
func recoveredReceiptsResolveRemovalsAndCancellationWithoutResubmission() async throws {
  var state = workspaceWithPhotos(remote: true)
  let account = state.account.id
  let voyage = state.voyages[0]
  var intent = try PublicationIntent.review(voyage: voyage, photos: state.photos, at: Date())
  intent.cancellationPending = true
  state.publicationIntents = [intent]
  state.photos[0].deleted = true
  state.photos[1].deleted = true
  let remote = StubSyncRemote()
  let events: [(OperationKind, OperationReceipt)] = [
    (.upload(photoId: state.photos[0].id, publicConsent: false), .deleted),
    (
      .removePhoto(photoId: state.photos[1].id, uploadKey: state.photos[1].uploadKey),
      .applied(targetId: state.photos[1].id, revision: "8", previousRevision: "7")
    ),
    (.cancelPublication(intentId: intent.id), .deleted),
  ]
  for (kind, receipt) in events {
    var op = OutboxOperation(accountId: account, generation: 0, voyageId: voyage.id, kind: kind)
    op.request = MutationRequest(method: "DELETE", path: "/example")
    op.state = .uncertain
    state.operations.append(op)
    switch kind {
    case .upload: await remote.setReceipt(receipt, id: state.photos[0].uploadKey)
    default: await remote.setReceipt(receipt, id: op.id)
    }
  }
  let store = try CoreDataWorkspaceStore(url: nil)
  try await store.insert(state)
  try await SyncCoordinator(store: store, remote: remote).run(
    accountId: account,
    network: .wifi(constrained: false)
  )
  let saved = try await store.read(accountId: account)
  #expect(saved.operations.allSatisfy { $0.state == .applied })
  #expect(saved.photos.first(where: { $0.id == state.photos[1].id })?.transfer == .removed)
  #expect(saved.publicationIntents[0].status == .canceled)
  #expect(!saved.publicationIntents[0].cancellationPending)
  #expect(await remote.submissions.isEmpty)
}

@Test
func publicationReceiptsAdvanceConnectedRevisionsOnlyForMatchingOperations() async throws {
  var state = workspaceWithPhotos(remote: true)
  let account = state.account.id
  let voyage = state.voyages[0]
  let intent = try PublicationIntent.review(voyage: voyage, photos: state.photos, at: Date())
  state.publicationIntents = [intent]
  let publish = OutboxOperation(
    accountId: account,
    generation: 0,
    voyageId: voyage.id,
    kind: .publish(intentId: intent.id)
  )
  let unpublish = OutboxOperation(
    accountId: account,
    generation: 0,
    voyageId: voyage.id,
    kind: .unpublish
  )
  state.operations = [publish, unpublish]
  let store = try CoreDataWorkspaceStore(url: nil)
  try await store.insert(state)
  let coordinator = SyncCoordinator(store: store, remote: StubSyncRemote())
  let receipt = OperationReceipt.publication(
    intentId: UUID(),
    status: .published,
    revision: "8",
    confirmedPublished: true,
    previousRevision: "7"
  )
  await #expect(throws: WorkspaceError.malformedReceipt) {
    try await coordinator.persist(receipt, operation: unpublish, generation: 0, published: nil)
  }
  try await coordinator.persist(receipt, operation: publish, generation: 0, published: nil)
  let published = try await store.read(accountId: account)
  #expect(published.voyages[0].revision == "8")
  #expect(published.voyages[0].confirmedPublished)
  #expect(published.operations.first(where: { $0.id == unpublish.id })?.state == .waiting)
  try await coordinator.persist(
    .applied(targetId: voyage.id, revision: "9", previousRevision: "8"),
    operation: unpublish,
    generation: 0,
    published: nil
  )
  #expect(try await store.read(accountId: account).voyages[0].confirmedPublished)
}

@Test
func schedulingRotatesVoyagesAndSkipsBlockedWorkAndUploadsAwaitingWifi() async throws {
  var state = workspaceWithPhotos(remote: true)
  let account = state.account.id
  let first = state.voyages[0].id
  let second = LocalVoyage(ownerId: account, fields: VoyageFields(title: "Second"))
  let blocked = LocalVoyage(ownerId: account, fields: VoyageFields(title: "Blocked"))
  state.voyages += [second, blocked]
  let kinds: [(UUID, OperationKind)] = [
    (first, .edit(state.voyages[0].fields)), (first, .edit(state.voyages[0].fields)),
    (second.id, .create(second.fields)),
    (blocked.id, .create(blocked.fields)), (blocked.id, .edit(blocked.fields)),
    (first, .upload(photoId: state.photos[0].id, publicConsent: false)),
  ]
  for (i, pair) in kinds.enumerated() {
    let id = try #require(UUID(uuidString: "00000000-0000-0000-0000-00000000000\(i)"))
    var op = OutboxOperation(
      id: id,
      accountId: account,
      generation: 0,
      voyageId: pair.0,
      kind: pair.1
    )
    if i == 3 { op.state = .attention }
    if i == 5 { op.request = MutationRequest(method: "POST", path: "/upload") }
    state.operations.append(op)
  }
  let store = try CoreDataWorkspaceStore(url: nil)
  try await store.insert(state)
  let remote = StubSyncRemote()
  await remote.setOutcomes([.inProgress, .inProgress, .inProgress])
  try await SyncCoordinator(store: store, remote: remote).run(
    accountId: account,
    network: .wifi(constrained: false)
  )
  #expect(await remote.submissions.map { $0.0 } == [0, 2, 1].map { state.operations[$0].id })
  let saved = try await store.read(accountId: account)
  #expect(saved.operations.first(where: { $0.id == state.operations[4].id })?.state == .waiting)
  #expect(saved.operations.first(where: { $0.id == state.operations[5].id })?.state == .waiting)
}

@Test
func publishingWaitsForTheSubmittedOrderButEditsCanProceed() async throws {
  var state = workspaceWithPhotos(remote: true)
  let voyage = state.voyages[0]
  let account = state.account.id
  var order = OutboxOperation(
    accountId: account,
    generation: 0,
    voyageId: voyage.id,
    kind: .order(state.photos.map(\.id))
  )
  order.request = MutationRequest(method: "PUT", path: "/example")
  order.state = .submitted
  state.operations = [order]
  let store = try CoreDataWorkspaceStore(url: nil)
  try await store.insert(state)
  let repo = LocalRepository(store: store)
  try await repo.editVoyage(
    accountId: account,
    voyageId: voyage.id,
    fields: VoyageFields(title: "New title", description: "Edit")
  )
  let id = try await repo.queuePublication(accountId: account, voyageId: voyage.id)
  let saved = try await store.read(accountId: account)
  let publication = try #require(saved.operations.first { $0.id == id })
  #expect(publication.dependencies.contains(order.id))
  let edit = try #require(
    saved.operations.first {
      if case .edit = $0.kind { return true }; return false
    }
  )
  #expect(!edit.dependencies.contains(order.id))
}

@Test
func firstPhotoAndPlaceholderStartAtZeroAndAReplacementKeepsItsSourceIdentity() async throws {
  var state = workspaceWithPhotos()
  let account = state.account.id
  let voyage = state.voyages[0]
  let other = LocalVoyage(ownerId: account, fields: voyage.fields)
  state.voyages.append(other)
  var photo = state.photos[0]
  photo.order = 5
  state.photos = []
  let store = try CoreDataWorkspaceStore(url: nil)
  try await store.insert(state)
  let repo = LocalRepository(store: store)
  try await repo.addPhoto(accountId: account, photo: photo)
  let placeholder = try await repo.beginImport(
    accountId: account,
    voyageId: other.id,
    filename: "first.jpg"
  )
  let saved = try await store.read(accountId: account)
  #expect(saved.photos.count == 2)
  #expect(saved.photos.allSatisfy { $0.order == 0 })
  let replacement = try await repo.beginReplacement(
    accountId: account,
    photoId: placeholder,
    filename: "second.jpg"
  )
  let updated = try await store.read(accountId: account)
  #expect(updated.photos.first { $0.id == replacement }?.replacesPhotoId == placeholder)
}
