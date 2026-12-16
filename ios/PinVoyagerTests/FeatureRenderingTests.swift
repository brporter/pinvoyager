import PinVoyagerData
import PinVoyagerDomain
import SwiftUI
import XCTest

@testable import PinVoyager

@MainActor
final class FeatureRenderingTests: XCTestCase {
  private func offlineModel() throws -> AppModel {
    let directory = try temporaryDirectory()
    addTeardownBlock { try FileManager.default.removeItem(at: directory) }
    let credentials = TestCredentials()
    let model = AppModel(
      store: try CoreDataWorkspaceStore(url: nil),
      client: APIClient(
        origin: try testOrigin(),
        transport: StubHTTP([]),
        credentials: credentials
      ),
      credentials: credentials,
      vault: try FileVault(root: directory)
    )
    model.network = .offline
    return model
  }

  private func render<V: View>(
    _ content: V,
    model: AppModel,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    let router = SceneRouter()
    let root = content.environment(model).environment(router).environment(WindowContext())
      .environment(\.dynamicTypeSize, .accessibility1)
    let host = UIHostingController(rootView: root)
    let size = CGSize(width: 390, height: 844)
    host.view.frame = CGRect(origin: .zero, size: size)
    host.view.layoutIfNeeded()
    let measured = host.sizeThatFits(in: size)
    XCTAssertGreaterThan(measured.height, 0, file: file, line: line)
    XCTAssertGreaterThan(measured.width, 0, file: file, line: line)
    XCTAssertFalse(router.showingSignIn, file: file, line: line)
    XCTAssertFalse(router.showingCreation, file: file, line: line)
  }

  func testGuestPagesDoNotRequireAnAccount() throws {
    let model = try offlineModel()
    render(DiscoverView(), model: model)
    render(MyVoyagesView(), model: model)
    render(AccountView(), model: model)
    render(SignInView(), model: model)
    render(HelpView(), model: model)
    render(ProfileView(identifier: "traveler"), model: model)
    render(ReportView(target: "voyage", subject: "Winter"), model: model)
    render(DeletionRecoveryView(), model: model)
    render(RemoteVoyageView(id: UUID()), model: model)
    XCTAssertNil(model.workspace)
    XCTAssertNil(model.activeAccountId)
    XCTAssertTrue(model.discover.isEmpty)
  }

  func testOfflineAccountPagesPreserveSession() throws {
    let model = try offlineModel()
    let state = unlockedWorkspace()
    model.activeAccountId = state.account.id
    model.workspace = state
    render(AccountView(), model: model)
    render(DisplayNameView(), model: model)
    render(SignInMethodsView(), model: model)
    render(BlockedAccountsView(), model: model)
    render(DeleteAccountView(), model: model)
    render(SyncSettingsView(), model: model)
    render(ManageDownloadsView(), model: model)
    render(ExportVoyagePickerView(), model: model)
    render(MyVoyagesView(), model: model)
    XCTAssertEqual(model.activeAccountId, state.account.id)
    XCTAssertTrue(model.workspace?.operations.isEmpty == true)
  }

  func testOfflineVoyagePagesDoNotQueueEdits() throws {
    let model = try offlineModel()
    let state = workspaceWithPhotos()
    let voyage = try XCTUnwrap(state.voyages.first)
    model.activeAccountId = state.account.id
    model.workspace = state
    render(MyVoyagesView(), model: model)
    render(LocalVoyageView(id: voyage.id), model: model)
    render(VoyageEditor(voyage: voyage), model: model)
    render(ManagePhotosView(voyage: voyage), model: model)
    let photo = try XCTUnwrap(state.photos.first)
    render(PhotoRecoveryView(photo: photo), model: model)
    render(OwnerGallery(voyageId: voyage.id, selectedId: photo.id), model: model)
    render(PhotoImportView(voyage: voyage), model: model)
    render(SyncView(), model: model)
    render(SyncView(voyageId: voyage.id), model: model)
    render(PublicationReview(voyageId: voyage.id), model: model)
    render(ExportVoyageView(voyageId: voyage.id), model: model)
    XCTAssertEqual(model.workspace?.voyages.first?.fields, voyage.fields)
    XCTAssertEqual(model.workspace?.photos.map(\.id), state.photos.map(\.id))
    XCTAssertTrue(model.workspace?.operations.isEmpty == true)
  }
}

extension FeatureRenderingTests {
  func testPendingOperationLabelsDoNotExposePayloads() {
    let id = UUID()
    let fields = VoyageFields(title: "Sensitive", description: "Another private value")
    let titles: [(OperationKind, String)] = [
      (.create(fields), "Create draft"),
      (.edit(fields), "Save voyage details"),
      (.upload(photoId: id, publicConsent: true), "Upload photograph"),
      (.order([id]), "Save photo order"),
      (.removePhoto(photoId: id, uploadKey: UUID()), "Remove photograph"),
      (.deleteVoyage, "Delete voyage"),
      (.unpublish, "Make voyage private"),
      (.publish(intentId: id), "Request publication"),
      (.cancelPublication(intentId: id), "Cancel publication"),
      (.block(userId: id, blocked: true), "Update blocked traveler"),
      (.report(target: "private", reason: "privacy", details: "sensitive"), "Send report"),
    ]
    for (kind, title) in titles {
      XCTAssertEqual(kind.activityTitle, title)
    }
  }

  func testDeletionProgressDistinguishesPreparationFromCompletion() {
    XCTAssertTrue(AccountDeletionStatus.preparing.message.contains("not been confirmed"))
    XCTAssertTrue(AccountDeletionStatus.prepared.message.contains("remains active"))
    XCTAssertTrue(AccountDeletionStatus.confirming.message.contains("Checking"))
    XCTAssertTrue(AccountDeletionStatus.deleting.message.contains("cleanup continues"))
    XCTAssertEqual(AccountDeletionStatus.complete.message, "Account deletion is complete.")
    XCTAssertTrue(AccountDeletionStatus.expired.message.contains("Authenticate again"))
  }
}
