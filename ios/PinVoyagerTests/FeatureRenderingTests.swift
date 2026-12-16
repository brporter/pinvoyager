import PhotosUI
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

extension FeatureRenderingTests {
  private func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: Fixtures.directory("api").appendingPathComponent(name + ".json"))
  }

  func testConflictDraftRestorationAndLocalOrder() throws {
    let model = try offlineModel()
    var state = workspaceWithPhotos(remote: true)
    let voyage = try XCTUnwrap(state.voyages.first)
    let local = LocalPhoto(voyageId: voyage.id, filename: "unsubmitted.jpg")
    state.photos.append(local)
    let web = try XCTUnwrap(state.photos.first?.serverId)
    let arriving = UUID()
    var review = ConflictReview(
      voyageId: voyage.id,
      generation: state.account.generation,
      mine: voyage.fields,
      website: VoyageFields(title: "Published", description: nil),
      revision: "8",
      published: true,
      websitePhotos: [arriving, web]
    )
    review.makePrivate = true
    review.choices = ["title": .local, "description": .remote, "granularity": .local]
    review.readded = [local.id]
    model.activeAccountId = state.account.id
    model.workspace = state
    XCTAssertNil(ResolutionDraft().workingReview)
    let choices: [PhotoConflictChoice?] = [
      nil, .website, .websiteAppendingLocal,
      .arranged([.local(local.id), .website(web), .website(arriving)]),
    ]
    for choice in choices {
      review.photoChoice = choice
      var draft = ResolutionDraft(review, photos: state.photos)
      XCTAssertEqual(draft.workingReview, review)
      if case .arranged(let order) = choice {
        XCTAssertEqual(draft.combined, order)
      } else {
        XCTAssertEqual(draft.combined, [.website(arriving), .website(web), .local(local.id)])
      }
      draft.choices["title"] = .remote
      XCTAssertEqual(draft.workingReview?.resolvedFields.title, "Published")
      XCTAssertEqual(review.resolvedFields.title, voyage.fields.title)
      let kind: OperationKind = choice == nil ? .unpublish : .order([web])
      let operation = OutboxOperation(
        accountId: state.account.id,
        generation: state.account.generation,
        voyageId: voyage.id,
        kind: kind
      )
      render(ConflictResolutionView(operation: operation, draft: draft), model: model)
      model.network = .wifi(constrained: false)
      let session = ResolutionSession(draft: draft)
      let form = ResolutionForm(
        model: model,
        operation: operation,
        session: session,
        close: { XCTFail() }
      )
      XCTAssertFalse(form.disabled)
      XCTAssertEqual(form.choice("unassigned").wrappedValue, .needsChoice)
      XCTAssertEqual(form.photoName(.local(UUID())), "Saved photograph")
      XCTAssertEqual(form.photoName(.website(web)), state.photos[0].filename)
      XCTAssertEqual(form.photoName(.website(arriving)), "Website photo 1")
      _ = form.photoOptions.content(.append)
      for photo in state.photos {
        render(form.savedPhoto(photo, websiteIDs: Set(review.websitePhotos)), model: model)
      }
      if choice == nil {
        session.draft.makePrivate = nil
      } else {
        session.draft.photoReview = nil
        session.draft.review?.mine.description = nil
        form.move([0], 3)
        XCTAssertEqual(session.draft.combined.last, draft.combined.first)
      }
      XCTAssertTrue(form.disabled)
      session.error = "Review failed"
      render(form, model: model)
      model.network = .offline
    }
    XCTAssertTrue(model.workspace?.operations.isEmpty == true)
  }

  func testPublicContentAndGalleryWithChangingAccess() async throws {
    let model = try offlineModel()
    model.network = .wifi(constrained: false)
    let access = model.publicAccess
    let data = try fixture("voyage_detail")
    let voyage = try APIJSON.decoder().decode(RemoteVoyage.self, from: data)
    let selected = try XCTUnwrap(voyage.photos.first)
    let selection = GallerySelection(
      photos: voyage.photos,
      selectedId: selected.id,
      members: [selected.id]
    )
    render(RemoteGallery(selection: selection), model: model)
    XCTAssertEqual(selection.selectedId, selected.id)
    render(RemoteVoyageView(id: voyage.id, initial: (voyage, access)), model: model)
    let list = try fixture("voyage_list")
    let page = try APIJSON.decoder().decode(VoyagePage.self, from: list)
    model.discover = page.voyages
    model.discoverCursor = "more"
    model.discoverError = "Retry"
    render(DiscoverView(), model: model)
    render(VoyageCard(voyage: try XCTUnwrap(page.voyages.first)), model: model)
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: list) as? [String: Any])
    let profile = try JSONSerialization.data(withJSONObject: [
      "user": ["id": voyage.ownerId.uuidString, "display_name": "traveler"],
      "voyages": try XCTUnwrap(json["voyages"]), "next_before": "more",
    ])
    let presentation = ProfilePresentation(
      identifier: "traveler",
      client: APIClient(
        origin: try testOrigin(),
        transport: StubHTTP([HTTPResponse(status: 200, body: profile)]),
        credentials: TestCredentials()
      )
    )
    await presentation.load(refresh: true, access: access) { $0 == model.publicAccess }
    XCTAssertEqual(presentation.profile?.user.id, voyage.ownerId)
    render(ProfileView(identifier: "traveler", presentation: presentation), model: model)
    model.network = .offline
    XCTAssertNotEqual(presentation.loadedAccess, model.publicAccess)
    render(RemoteVoyageView(id: voyage.id, initial: (voyage, access)), model: model)
    render(ProfileView(identifier: "traveler", presentation: presentation), model: model)
    XCTAssertNil(model.activeAccountId)
  }

  func testMapAndPrecisionPreviewsRequireExplicitSelection() throws {
    let model = try offlineModel()
    let position = Coordinate(latitude: 47.4, longitude: -122.2)
    let pin = MapPhotoPin(id: UUID(), coordinate: position)
    render(
      VoyageMapView(pins: [pin], selectedPhotoId: pin.id) { _ in XCTFail("Unexpected selection") },
      model: model
    )
    for choice in Granularity.allCases + [.unsupported] {
      render(
        PrecisionPickerView(initial: choice, coordinate: position) { _ in
          XCTFail("A preview cannot commit location changes")
        },
        model: model
      )
      render(PrecisionPreview(granularity: choice, coordinate: nil), model: model)
    }
    render(BundledLegalView(id: "privacy"), model: model)
    XCTAssertNil(model.workspace)
  }
}

extension FeatureRenderingTests {
  func testAccountRoutesPreserveOfflineWork() throws {
    let model = try offlineModel()
    var state = workspaceWithPhotos(remote: true)
    let voyage = try XCTUnwrap(state.voyages.first)
    var operation = OutboxOperation(
      accountId: state.account.id,
      generation: state.account.generation,
      voyageId: voyage.id,
      kind: .edit(voyage.fields)
    )
    operation.state = .conflict
    state.operations = [operation]
    model.activeAccountId = state.account.id
    model.workspace = state
    let root = RootView(model: model)
    let routes: [SceneDestination] = [
      .voyage(try XCTUnwrap(voyage.serverId)), .profile("traveler"), .localVoyage(voyage.id),
      .voyageSync(voyage.id), .legal("privacy"), .conflict(operation.id), .conflict(UUID()),
      .downloads, .export, .exportVoyage(voyage.id), .preferences, .help, .ownProfile,
      .displayName, .signInMethods, .blocked, .deletion, .deletionRecovery,
    ]
    for route in routes {
      let scene = SceneContent(
        model: model,
        router: SceneRouter(),
        window: WindowContext(),
        restored: .constant(false),
        savedRoutes: .constant(Data()),
        savedAccount: .constant("")
      )
      render(scene.accountDestination(route), model: model)
    }
    render(root.environment(\.horizontalSizeClass, .regular), model: model)
    XCTAssertEqual(model.activeAccountId, state.account.id)
    XCTAssertEqual(model.workspace?.operations.first?.state, .conflict)
    XCTAssertEqual(model.workspace?.photos.map(\.id), state.photos.map(\.id))
  }

  func testOfflineConflictPersistsLatestChoice() async throws {
    let model = try offlineModel()
    var state = workspaceWithPhotos(remote: true)
    let voyage = try XCTUnwrap(state.voyages.first)
    var operation = OutboxOperation(
      accountId: state.account.id,
      generation: state.account.generation,
      voyageId: voyage.id,
      kind: .edit(voyage.fields),
      expectedRevision: "7"
    )
    operation.state = .conflict
    state.operations = [operation]
    let session = ResolutionSession()
    XCTAssertTrue(session.photos(for: voyage.id, model: model).isEmpty)
    await session.load(model: model, operation: operation)
    XCTAssertTrue(session.error?.contains("No remote voyage") == true)
    XCTAssertNil(session.save(model: model, operation: operation) { XCTFail() })
    model.activeAccountId = state.account.id
    model.workspace = state
    try await model.store.insert(state)
    let missing = ResolutionSession()
    await missing.load(model: model, operation: operation)
    XCTAssertNotNil(missing.error)
    XCTAssertFalse(missing.unavailable)
    let review = ConflictReview(
      voyageId: voyage.id,
      generation: state.account.generation,
      mine: voyage.fields,
      website: VoyageFields(title: "Website"),
      revision: "8",
      published: false,
      websitePhotos: []
    )
    try await model.store.update(accountId: state.account.id) { $0.conflictReviews = [review] }
    let editor = ResolutionSession()
    await editor.load(model: model, operation: operation)
    XCTAssertEqual(editor.draft.workingReview, review)
    for choice in [FieldResolution.remote, .local] {
      editor.draft.choices["title"] = choice
      editor.persist(editor.draft.workingReview, model: model, operation: operation)
    }
    let save = try XCTUnwrap(
      editor.save(model: model, operation: operation) {
        XCTFail("An offline save should keep the review open")
      }
    )
    XCTAssertTrue(editor.saving)
    await save.value
    XCTAssertNil(editor.error)
    XCTAssertFalse(editor.saving)
    XCTAssertTrue(editor.savedLocally)
    let reopened = ResolutionSession()
    await reopened.load(model: model, operation: operation)
    XCTAssertEqual(reopened.draft.choices["title"], .local)
    XCTAssertEqual(model.workspace?.operations.first?.state, .conflict)
  }
}

extension FeatureRenderingTests {
  func testLocalAndRemoteVoyageDeletion() async throws {
    for remote in [false, true] {
      let model = try offlineModel()
      var state = workspaceWithPhotos(remote: remote)
      state.photos.removeAll()
      let voyage = try XCTUnwrap(state.voyages.first)
      let account = state.account.id
      let deletion = VoyageDeletion(voyage: voyage, workspace: state)
      XCTAssertEqual(deletion.localOnly, !remote)
      try await model.store.insert(state)
      await model.restore(accountId: account)
      await deletion.perform(account: account, model: model)
      XCTAssertNil(model.error)
      let saved = try await model.store.read(accountId: account)
      XCTAssertTrue(model.localVoyages.isEmpty)
      XCTAssertEqual(saved.canUndoVoyageDeletion(voyage.id), remote)
      if remote {
        render(MyVoyagesView(), model: model)
        try await model.repository.undoVoyageDeletion(accountId: account, voyageId: voyage.id)
        await model.reloadWorkspace()
        XCTAssertEqual(model.localVoyages.first?.id, voyage.id)
      }
    }
  }

  func testUnconfirmedUploadPreventsLocalDiscard() throws {
    var state = workspaceWithPhotos()
    let voyage = try XCTUnwrap(state.voyages.first)
    var create = OutboxOperation(
      accountId: state.account.id,
      generation: state.account.generation,
      voyageId: voyage.id,
      kind: .create(voyage.fields)
    )
    state.operations = [create]
    XCTAssertTrue(VoyageDeletion(voyage: voyage, workspace: state).localOnly)
    create.request = MutationRequest(method: "POST", path: "/voyages", revision: nil)
    state.operations = [create]
    XCTAssertFalse(VoyageDeletion(voyage: voyage, workspace: state).localOnly)
    XCTAssertFalse(VoyageDeletion(voyage: voyage, workspace: nil).localOnly)
  }
}

private struct ReplacementImage: PhotoAcquiring {
  let filename = "replacement.jpg"
  let bytes: Data

  func acquire() throws -> URL {
    let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
    try bytes.write(to: url)
    return url
  }
}

extension FeatureRenderingTests {
  func testReplacementAfterMissingOriginal() async throws {
    let model = try offlineModel()
    let state = workspaceWithPhotos(remote: true)
    let photo = try XCTUnwrap(state.photos.first)
    let recovery = PhotoRecovery()
    let closed = await recovery.save(
      .smaller(512),
      photo: photo,
      model: model,
      publicConsent: false
    )
    XCTAssertFalse(closed)
    XCTAssertNil(recovery.error)
    try await model.store.insert(state)
    await model.restore(accountId: state.account.id)
    let missing = await recovery.save(
      .smaller(512),
      photo: photo,
      model: model,
      publicConsent: false
    )
    XCTAssertFalse(missing)
    XCTAssertNotNil(recovery.error)
    XCTAssertFalse(recovery.working)
    XCTAssertEqual(model.workspace?.photos.first?.deleted, false)
    let bytes = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 60)).jpegData(
      withCompressionQuality: 0.9
    ) {
      UIColor.systemBlue.setFill()
      $0.fill(CGRect(x: 0, y: 0, width: 80, height: 60))
    }
    var dismissed = false
    let form = RecoveryForm(
      model: model,
      photo: photo,
      recovery: recovery,
      close: { dismissed = true }
    )
    await form.recover(.replacement(ReplacementImage(bytes: bytes)))
    XCTAssertTrue(dismissed)
    XCTAssertFalse(recovery.working)
    XCTAssertNil(recovery.error)
    let photos = try XCTUnwrap(model.workspace?.photos)
    XCTAssertEqual(photos.first { $0.id == photo.id }?.deleted, true)
    let copy = try XCTUnwrap(photos.first { $0.filename == "replacement.jpg" })
    XCTAssertNotEqual(copy.uploadKey, photo.uploadKey)
    XCTAssertNotNil(copy.source)
    XCTAssertEqual(copy.order, photo.order)
  }
}

extension FeatureRenderingTests {
  func testOnlinePrecisionPreviewUsesPublicLocation() throws {
    let model = try offlineModel()
    model.network = .wifi(constrained: false)
    let coordinate = Coordinate(latitude: 82.1234, longitude: -122.2345)
    for choice in Granularity.allCases {
      let preview = PrecisionPreview(granularity: choice, coordinate: coordinate)
      XCTAssertEqual(preview.example, choice.apply(coordinate))
      if choice != .exact { XCTAssertNotEqual(preview.example, coordinate) }
      render(preview, model: model)
    }
    let fallback = PrecisionPreview(granularity: .exact, coordinate: nil)
    XCTAssertEqual(fallback.example, Coordinate(latitude: 37.7749, longitude: -122.4194))
    render(fallback, model: model)
  }
}

extension FeatureRenderingTests {
  func testStartupFailureOffersRecoveryWithoutReopeningTheStore() async throws {
    let model = try offlineModel()
    let bootstrap = AppBootstrap(makeStore: { _ in throw CocoaError(.fileReadCorruptFile) })
    render(StartupView(bootstrap: bootstrap), model: model)
    await bootstrap.start()
    let failure = try XCTUnwrap(bootstrap.error)
    render(StartupView(bootstrap: bootstrap), model: model)
    XCTAssertNil(bootstrap.model)
    XCTAssertEqual(bootstrap.error, failure)
  }

  func testProviderChoicesWaitForUserAction() throws {
    let model = try offlineModel()
    model.network = .wifi(constrained: false)
    model.capabilityChecked = true
    render(SignInView(), model: model)
    model.capabilities = try APIJSON.decoder().decode(
      ClientCapabilities.self,
      from: fixture("native_capabilities")
    )
    render(SignInView(linking: true), model: model)
    for provider in ["apple", "google", "microsoft"] {
      render(
        ProviderSignInButton(provider: provider) { XCTFail("Unexpected sign-in") },
        model: model
      )
    }
    XCTAssertNil(model.activeAccountId)
    XCTAssertNil(model.workspace)
  }
}

extension FeatureRenderingTests {
  func testUnavailableDestinationRecoveryAndDiscardAreSeparateDecisions() async throws {
    var state = workspaceWithPhotos(remote: true)
    let voyage = try XCTUnwrap(state.voyages.first)
    state.photos.removeAll()
    var operation = OutboxOperation(
      accountId: state.account.id,
      generation: state.account.generation,
      voyageId: voyage.id,
      kind: .edit(voyage.fields)
    )
    operation.state = .conflict
    state.operations = [operation]
    let folder = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let app = try await makeSettingsApp(
      state,
      vault: try FileVault(root: folder),
      replies: [response(404, "{}")]
    )
    let session = ResolutionSession()
    app.network = .wifi(constrained: false)
    await session.load(model: app, operation: operation)
    XCTAssertTrue(session.unavailable)
    session.error = "Could not restore this voyage"
    render(ConflictResolutionView(operation: operation, session: session), model: app)
    session.error = nil
    XCTAssertEqual(app.localVoyages.count, 1)
    app.network = .offline
    var dismissed = false
    let form = ResolutionForm(
      model: app,
      operation: operation,
      session: session,
      close: { dismissed = true }
    )
    form.recover()
    try await awaitFeature { dismissed }
    XCTAssertTrue(dismissed)
    XCTAssertNil(session.error)
    let copy = try XCTUnwrap(app.localVoyages.first { $0.id != voyage.id })
    XCTAssertNil(copy.serverId)
    XCTAssertFalse(copy.confirmedPublished)
    XCTAssertEqual(copy.fields, voyage.fields)
    XCTAssertEqual(app.workspace?.operations.first { $0.id == operation.id }?.state, .conflict)
    dismissed = false
    form.confirmDiscard()
    XCTAssertTrue(session.discardConfirmation)
    form.discard()
    try await awaitFeature { dismissed }
    XCTAssertTrue(dismissed)
    XCTAssertNil(session.error)
    XCTAssertEqual(app.localVoyages.map(\.id), [copy.id])
    XCTAssertEqual(app.workspace?.operations.first { $0.id == operation.id }?.state, .canceled)
  }

  func testRetainedPhotoUsesNewUploadIdentity() async throws {
    let state = workspaceWithPhotos(remote: true)
    let original = try XCTUnwrap(state.photos.first)
    let app = try await makeSettingsApp(state)
    let session = ResolutionSession()
    let missing = LocalPhoto(voyageId: original.voyageId, filename: "missing.jpg")
    await session.addAgain(missing, model: app, publicConsent: false)?.value
    XCTAssertNotNil(session.error)
    XCTAssertTrue(session.draft.combined.isEmpty)
    session.error = nil
    let operation = OutboxOperation(
      accountId: state.account.id,
      generation: state.account.generation,
      voyageId: original.voyageId,
      kind: .order([])
    )
    let form = ResolutionForm(
      model: app,
      operation: operation,
      session: session,
      close: { XCTFail() }
    )
    form.add(original)()
    try await awaitFeature { app.workspace?.photos.contains { $0.serverId == nil } == true }
    XCTAssertNil(session.error)
    XCTAssertTrue(session.draft.readded.contains(original.id))
    let copy = try XCTUnwrap(app.workspace?.photos.first { $0.serverId == nil })
    XCTAssertNotEqual(copy.uploadKey, original.uploadKey)
    XCTAssertEqual(copy.source, original.source)
    XCTAssertEqual(session.draft.combined, [.local(copy.id)])
  }
}

extension FeatureRenderingTests {
  func testSavedLegalDocumentsAndMissingPage() async throws {
    let model = try offlineModel()
    for id in ["privacy", "absent"] {
      let state = LegalPresentation()
      let page = BundledLegalView(id: id, presentation: state)
      let window = try hostFeature(page, app: model, router: SceneRouter())
      defer { window.isHidden = true }
      try await awaitFeature { state.document != nil || state.error != nil }
      if id == "privacy" {
        XCTAssertEqual(state.document?.id, id)
        XCTAssertNil(state.error)
      } else {
        XCTAssertNil(state.document)
        XCTAssertNotNil(state.error)
      }
      render(page, model: model)
    }
  }

  func testRecoveryRequiresPublicConsentAndResetsFailedSelection() async throws {
    var state = workspaceWithPhotos(remote: true)
    state.voyages[0].confirmedPublished = true
    let model = try offlineModel()
    let photo = state.photos[0]
    let recovery = PhotoRecovery()
    let form = RecoveryForm(
      model: model,
      photo: photo,
      recovery: recovery,
      close: { XCTFail("No replacement was saved") }
    )
    recovery.selected = PhotosPickerItem(itemIdentifier: "unavailable")
    form.selected(nil, recovery.selected)
    try await awaitFeature { recovery.selected == nil }
    try await model.store.insert(state)
    await model.restore(accountId: state.account.id)
    XCTAssertTrue(form.disabled)
    let window = try hostFeature(PhotoRecoveryView(photo: photo), app: model, router: SceneRouter())
    defer { window.isHidden = true }
    recovery.publicConsent = true
    XCTAssertFalse(form.disabled)
    form.smaller()
    try await awaitFeature { recovery.error != nil }
    render(form, model: model)
  }
}

extension FeatureRenderingTests {
  func testOnlineReviewRetainsChoicesAndRequiresReconfirmation() async throws {
    var state = workspaceWithPhotos(remote: true)
    let account = state.account.id
    let voyage = state.voyages[0]
    let server = try XCTUnwrap(voyage.serverId)
    var operation = OutboxOperation(
      accountId: account,
      generation: state.account.generation,
      voyageId: voyage.id,
      kind: .edit(voyage.fields),
      expectedRevision: "7"
    )
    operation.state = .conflict
    operation.request = MutationRequest(method: "PATCH", path: "/original", revision: "7")
    state.operations = [operation]
    var replies = [HTTPResponse]()
    for revision in ["12", "13", "13"] {
      let snapshot = conflictSnapshot(account: account, voyage: server, revision: revision, ids: [])
      let detail = HTTPResponse(status: 200, body: try APIJSON.encode(snapshot.voyage))
      replies += [detail, response(200, #"{"photos":[],"next_before":null}"#), detail]
    }
    let model = try await makeSettingsApp(state, replies: replies)
    let session = ResolutionSession()
    var closed = false
    let form = ResolutionForm(
      model: model,
      operation: operation,
      session: session,
      close: { closed = true }
    )
    await form.load()
    XCTAssertNotNil(session.error)
    render(form, model: model)
    model.network = .wifi(constrained: false)
    form.retry()
    try await awaitFeature { session.draft.review?.revision == "12" }
    let old = session.draft.workingReview
    let title = form.choice("title")
    title.wrappedValue = .local
    XCTAssertEqual(title.wrappedValue, .local)
    form.choice("description").wrappedValue = .remote
    form.choice("granularity").wrappedValue = .local
    form.changed(old, session.draft.workingReview)
    XCTAssertFalse(form.disabled)
    form.save()
    XCTAssertTrue(form.disabled)
    try await awaitFeature { !session.saving }
    XCTAssertFalse(closed)
    XCTAssertEqual(session.draft.review?.revision, "13")
    XCTAssertTrue(session.error?.contains("changed again") == true)
    XCTAssertEqual(title.wrappedValue, .local)
    form.save()
    try await awaitFeature { !session.saving }
    XCTAssertTrue(closed)
    XCTAssertNil(session.error)
    XCTAssertEqual(model.workspace?.voyages.first?.fields.title, voyage.fields.title)
    XCTAssertEqual(model.workspace?.voyages.first?.fields.description, "Website description")
  }
}
