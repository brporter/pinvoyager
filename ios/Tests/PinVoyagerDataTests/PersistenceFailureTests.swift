import CoreData
import Foundation
import PinVoyagerDomain
import Testing

@testable import PinVoyagerData

@Test
func failedSavesRollbackInsertedAndDeletedObjects() async throws {
  let state = workspaceWithPhotos()
  let account = state.account.id
  let refusingInsert = try CoreDataWorkspaceStore(
    url: nil,
    save: { _ in throw CocoaError(.fileWriteOutOfSpace) }
  )
  await #expect(throws: CocoaError.self) { try await refusingInsert.insert(state) }
  #expect(try await refusingInsert.accountIds().isEmpty)
  let refusingDelete = try CoreDataWorkspaceStore(
    url: nil,
    save: { context in
      if !context.deletedObjects.isEmpty { throw CocoaError(.fileWriteNoPermission) }
      try context.save()
    }
  )
  try await refusingDelete.insert(state)
  await #expect(throws: CocoaError.self) { try await refusingDelete.remove(accountId: account) }
  let retained = try await refusingDelete.read(accountId: account)
  #expect(retained.voyages == state.voyages)
  #expect(Set(retained.photos.map(\.id)) == Set(state.photos.map(\.id)))
}

@Test
func missingPayloadAndMalformedJSONRemainDistinctFailures() throws {
  #expect(throws: WorkspaceError.missing) {
    try CoreDataWorkspaceStore.decodePayload(nil, as: LocalVoyage.self)
  }
  #expect(throws: DecodingError.self) {
    try CoreDataWorkspaceStore.decodePayload(Data([1, 2]), as: LocalVoyage.self)
  }
}
