import PinVoyagerData
import PinVoyagerDomain
import SwiftUI
import XCTest

@testable import PinVoyager

@MainActor
final class SyncViewTests: XCTestCase {
  func testRetryCancelAndPauseApplyOnlyToSelectedVoyage() async throws {
    var state = workspaceWithPhotos(remote: true)
    let voyage = state.voyages[0]
    let account = state.account.id
    let intent = try PublicationIntent.review(voyage: voyage, photos: state.photos, at: Date())
    state.publicationIntents = [intent]
    var operation = OutboxOperation(
      accountId: account,
      generation: 0,
      voyageId: voyage.id,
      kind: .edit(voyage.fields)
    )
    operation.state = .attention
    operation.attempts = 4
    operation.lastError = "Try again"
    operation.requestId = "test-reference"
    state.operations = [operation]
    let app = try await makeSettingsApp(state)
    await app.retrySyncOperation(accountId: account, operationId: operation.id)
    XCTAssertEqual(app.workspace?.operations.first?.state, .waiting)
    XCTAssertEqual(app.workspace?.operations.first?.attempts, 0)
    XCTAssertNil(app.workspace?.operations.first?.lastError)
    await app.toggleVoyageUploads(voyage, accountId: account)
    XCTAssertEqual(app.workspace?.voyages.first?.uploadsPaused, true)
    XCTAssertFalse(try XCTUnwrap(app.workspace).policy.areUploadsPaused)
    await app.cancelSyncPublication(accountId: account, intentId: intent.id)
    XCTAssertEqual(app.workspace?.publicationIntents.first?.status, .canceled)
    XCTAssertNil(app.error)
  }

  func testReportWaitsForItsOwnReceiptAndCannotBeQueuedTwice() async throws {
    let state = unlockedWorkspace()
    let app = try await makeSettingsApp(state)
    let report = ReportSubmission()
    for _ in 0..<2 {
      await report.submit(
        model: app,
        accountId: state.account.id,
        target: "voyage",
        reason: "spam",
        details: "duplicate"
      )
    }
    XCTAssertTrue(report.queued)
    XCTAssertFalse(report.received(in: app.workspace))
    XCTAssertEqual(app.workspace?.operations.count, 1)
    var workspace = try XCTUnwrap(app.workspace)
    workspace.operations[0].state = .applied
    XCTAssertTrue(report.received(in: workspace))
    XCTAssertFalse(report.received(in: nil))
    XCTAssertFalse(ReportSubmission().received(in: workspace))
  }

  func testOversizedReportCanBeCorrectedWithoutCreatingAPartialOperation() async throws {
    let state = unlockedWorkspace()
    let app = try await makeSettingsApp(state)
    let report = ReportSubmission()
    await report.submit(
      model: app,
      accountId: state.account.id,
      target: "voyage",
      reason: "spam",
      details: String(repeating: "a", count: 2001)
    )
    XCTAssertFalse(report.queued)
    XCTAssertNotNil(app.error)
    XCTAssertTrue(app.workspace?.operations.isEmpty == true)
    await report.submit(
      model: app,
      accountId: state.account.id,
      target: "voyage",
      reason: "spam",
      details: "edited"
    )
    XCTAssertTrue(report.queued)
  }
}

extension SyncViewTests {
  func testReviewingConflictsAndOfflineDownloadsDoesNotSubmitWork() async throws {
    var state = workspaceWithPhotos(remote: true)
    let account = state.account.id
    let voyage = state.voyages[0]
    var intent = try PublicationIntent.review(voyage: voyage, photos: state.photos, at: Date())
    intent.serverId = UUID()
    intent.status = .processing
    intent.cancellationPending = true
    state.publicationIntents = [intent]
    state.voyages[0].uploadsPaused = true
    state.photos[0].offlineCopy = OfflinePhotoCopy(
      revision: "7",
      variants: ["display": "downloads/display.webp"],
      byteCount: 3
    )
    state.photos[1].serverId = nil
    state.photos[1].importBatchId = UUID()
    state.photos[1].transfer = .saved
    state.blockedAccounts = [UUID(), UUID()]
    state.account.profile.isSiteAdmin = true
    for kind in [OperationKind.edit(voyage.fields), .deleteVoyage, .order([])] {
      var operation = OutboxOperation(
        accountId: account,
        generation: 0,
        voyageId: voyage.id,
        kind: kind
      )
      operation.state = kind == .order([]) ? .attention : .conflict
      operation.lastError = "Check the saved changes"
      operation.requestId = "review-reference"
      state.operations.append(operation)
    }
    let model = try await makeSettingsApp(state)
    let router = SceneRouter()
    let size = CGSize(width: 390, height: 4000)
    for page in [
      AnyView(SyncView()), AnyView(SyncView(voyageId: voyage.id)), AnyView(SyncSettingsView()),
      AnyView(ManageDownloadsView()), AnyView(BlockedAccountsView()),
      AnyView(ExportVoyagePickerView()),
      AnyView(HelpView()), AnyView(AccountView()), AnyView(ReportView(target: "voyage")),
    ] {
      let content = page.environment(model).environment(router).environment(WindowContext())
      let host = UIHostingController(rootView: content)
      host.view.frame = CGRect(origin: .zero, size: size)
      host.view.layoutIfNeeded()
      XCTAssertGreaterThan(host.sizeThatFits(in: size).height, 0)
    }
    let saved = try await model.store.read(accountId: account)
    XCTAssertEqual(Set(saved.operations.map(\.id)), Set(state.operations.map(\.id)))
    XCTAssertTrue(saved.operations.allSatisfy { $0.request == nil })
    XCTAssertEqual(saved.publicationIntents.first?.status, .processing)
    XCTAssertFalse(router.showingSignIn)
  }
}

extension SyncViewTests {
  func testSyncPreferencesApplyToSelectedAccountOrGuest() async throws {
    let state = unlockedWorkspace()
    let app = try await makeSettingsApp(state)
    let uploads = app.syncPreference(.uploadsPaused)
    XCTAssertFalse(uploads.wrappedValue)
    uploads.wrappedValue = true
    try await awaitFeature { uploads.wrappedValue }
    let saved = try await app.store.read(accountId: state.account.id)
    XCTAssertTrue(saved.policy.areUploadsPaused)
    XCTAssertFalse(app.guestPolicy.areUploadsPaused)
    app.workspace = nil
    app.activeAccountId = nil
    XCTAssertFalse(uploads.wrappedValue)
    let wifi = app.syncPreference(.wifiOnly)
    let initial = wifi.wrappedValue
    wifi.wrappedValue = !initial
    try await awaitFeature { wifi.wrappedValue != initial }
    let unchanged = try await app.store.read(accountId: state.account.id)
    XCTAssertEqual(unchanged.policy.wifiOnly, state.policy.wifiOnly)
    XCTAssertFalse(app.publicationNotifications.wrappedValue)
  }

  func testCellularExceptionOnlyEnablesPendingPhotosInOneBatch() async throws {
    var state = workspaceWithPhotos()
    let batch = UUID()
    state.photos[0].importBatchId = batch
    state.photos[1].importBatchId = UUID()
    state.photos[2].importBatchId = batch
    state.photos[2].serverId = UUID()
    let app = try await makeSettingsApp(state)
    let permission = app.batchCellularPermission(batch: batch, photos: [state.photos[0]])
    XCTAssertFalse(permission.wrappedValue)
    let selected = state.photos[0].id
    permission.wrappedValue = true
    try await awaitFeature {
      app.workspace?.photos.first { $0.id == selected }?.cellularException == true
    }
    let photos = try XCTUnwrap(app.workspace?.photos)
    XCTAssertEqual(photos.filter { $0.cellularException == true }.map(\.id), [selected])
    let enabled = app.batchCellularPermission(
      batch: batch,
      photos: photos.filter { $0.id == selected }
    )
    XCTAssertTrue(enabled.wrappedValue)
    enabled.wrappedValue = false
    try await awaitFeature {
      app.workspace?.photos.allSatisfy { $0.cellularException == nil } == true
    }
    XCTAssertNil(app.error)
  }

  func testOpeningSubmittedReportsNeverSubmitsAgain() async throws {
    let state = unlockedWorkspace()
    let app = try await makeSettingsApp(state)
    let report = ReportSubmission()
    await report.submit(
      model: app,
      accountId: state.account.id,
      target: "photo",
      reason: "spam",
      details: "duplicate"
    )
    let original = try XCTUnwrap(app.workspace?.operations.first)
    for received in [false, true] {
      if received { app.workspace?.operations[0].state = .applied }
      let window = try hostFeature(
        ReportView(target: "photo", subject: "Photo report", report: report),
        app: app,
        router: SceneRouter()
      )
      defer { window.isHidden = true }
      XCTAssertEqual(report.received(in: app.workspace), received)
      XCTAssertEqual(app.workspace?.operations.map(\.id), [original.id])
    }
  }
}

extension SyncViewTests {
  func testDisablingPublicationNotificationsPreservesPauseAndNetworkRules() async throws {
    var state = unlockedWorkspace()
    state.policy.notifyOnPublication = true
    state.policy.uploadsPaused = true
    let app = try await makeSettingsApp(state)
    let toggle = app.publicationNotifications
    XCTAssertTrue(toggle.wrappedValue)
    let window = try hostFeature(SyncSettingsView(), app: app, router: SceneRouter())
    defer { window.isHidden = true }
    toggle.wrappedValue = false
    try await awaitFeature { app.workspace?.policy.notifyOnPublication == false }
    let saved = try await app.store.read(accountId: state.account.id)
    XCTAssertEqual(saved.policy.notifyOnPublication, false)
    XCTAssertTrue(saved.policy.areUploadsPaused)
    XCTAssertEqual(saved.policy.wifiOnly, state.policy.wifiOnly)
    XCTAssertNil(app.error)
  }

  func testPausedSyncShowsAttentionAndConflictWithoutRetryingOrResolving() async throws {
    var state = workspaceWithPhotos(remote: true)
    state.policy.uploadsPaused = true
    let voyage = state.voyages[0]
    var retry = OutboxOperation(
      accountId: state.account.id,
      generation: 0,
      voyageId: voyage.id,
      kind: .edit(voyage.fields)
    )
    retry.state = .attention
    retry.attempts = 2
    var conflict = OutboxOperation(
      accountId: state.account.id,
      generation: 0,
      voyageId: voyage.id,
      kind: .deleteVoyage
    )
    conflict.state = .conflict
    state.operations = [retry, conflict]
    let app = try await makeSettingsApp(state)
    let window = try hostFeature(SyncView(), app: app, router: SceneRouter())
    defer { window.isHidden = true }
    let saved = try await app.store.read(accountId: state.account.id)
    XCTAssertEqual(saved.operations.first { $0.id == retry.id }?.attempts, 2)
    XCTAssertEqual(saved.operations.first { $0.id == conflict.id }?.state, .conflict)
    XCTAssertTrue(saved.policy.areUploadsPaused)
    XCTAssertFalse(app.syncing)
  }
}

extension SyncViewTests {
  func testReportButtonQueuesForSignedInUsersAndRedirectsGuestsAfterDismissal() async throws {
    for guest in [false, true] {
      let state = unlockedWorkspace()
      let app = try await makeSettingsApp(state)
      if guest { app.workspace = nil; app.activeAccountId = nil }
      let router = SceneRouter()
      let report = ReportSubmission()
      let buttons = FeatureButtons()
      let target = "voyage:\(UUID())"
      let view = ReportView(target: target, report: report).buttonStyle(
        FeatureButtons.Style(buttons: buttons)
      )
      let window = try hostFeature(view, app: app, router: router)
      defer { window.isHidden = true }
      try await buttons.pressLast()
      if guest {
        XCTAssertTrue(router.signInAfterDismiss)
        XCTAssertFalse(router.showingSignIn)
        router.sheetDismissed()
        XCTAssertTrue(router.showingSignIn)
        XCTAssertFalse(report.queued)
      } else {
        try await awaitFeature { report.queued && !report.submitting }
        XCTAssertFalse(router.showingSignIn)
        XCTAssertFalse(report.received(in: app.workspace))
        XCTAssertEqual(app.workspace?.operations.count, 1)
        XCTAssertEqual(
          app.workspace?.operations.first?.kind,
          .report(target: target, reason: "privacy_concern", details: "")
        )
      }
    }
  }

  func testSyncCancelButtonWithdrawsOnlyTheSelectedPublication() async throws {
    var state = workspaceWithPhotos(remote: true)
    let voyage = state.voyages[0]
    let intent = try PublicationIntent.review(voyage: voyage, photos: state.photos, at: Date())
    state.publicationIntents = [intent]
    let app = try await makeSettingsApp(state)
    let buttons = FeatureButtons()
    let window = try hostFeature(
      SyncView().buttonStyle(FeatureButtons.Style(buttons: buttons)).frame(height: 1600),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await buttons.pressLast(role: .destructive)
    try await awaitFeature { app.workspace?.publicationIntents.first?.status == .canceled }
    XCTAssertEqual(app.workspace?.publicationIntents.first?.id, intent.id)
    XCTAssertEqual(app.workspace?.voyages.first?.confirmedPublished, false)
    XCTAssertNil(app.error)
  }

  func testSyncRetryButtonRequeuesAttentionItem() async throws {
    var state = unlockedWorkspace()
    var operation = OutboxOperation(
      accountId: state.account.id,
      generation: 0,
      voyageId: nil,
      kind: .block(userId: UUID(), blocked: true)
    )
    operation.state = .attention
    operation.lastError = "Retry needed"
    operation.attempts = 2
    state.operations = [operation]
    let app = try await makeSettingsApp(state)
    let buttons = FeatureButtons()
    let window = try hostFeature(
      SyncView().buttonStyle(FeatureButtons.Style(buttons: buttons)).frame(height: 1600),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    try await buttons.pressLast()
    try await awaitFeature { app.workspace?.operations.first?.state == .waiting }
    XCTAssertEqual(app.workspace?.operations.first?.id, operation.id)
    XCTAssertEqual(app.workspace?.operations.first?.attempts, 0)
    XCTAssertNil(app.workspace?.operations.first?.lastError)
  }

  #if DEBUG
    func testNotificationDiagnosticsReadStatusWithoutChangingPermissions() async throws {
      let app = try await makeSettingsApp(unlockedWorkspace())
      let window = try hostFeature(
        NotificationPermissionDiagnostics(),
        app: app,
        router: SceneRouter()
      )
      defer { window.isHidden = true }
      let before = app.workspace?.policy.notifyOnPublication
      XCTAssertEqual(
        NotificationPermissionDiagnostics.label(.notDetermined),
        "Notification authorization: notDetermined"
      )
      XCTAssertEqual(
        NotificationPermissionDiagnostics.label(.authorized),
        "Notification authorization: 2"
      )
      await Task.yield()
      XCTAssertEqual(app.workspace?.policy.notifyOnPublication, before)
    }
  #endif

  func testMultipleImportBatchesRemainIndependentInSettings() async throws {
    var state = workspaceWithPhotos()
    state.photos[0].importBatchId = UUID()
    state.photos[1].importBatchId = UUID()
    let app = try await makeSettingsApp(state)
    let window = try hostFeature(
      SyncSettingsView().frame(height: 2800),
      app: app,
      router: SceneRouter()
    )
    defer { window.isHidden = true }
    XCTAssertEqual(Set(try XCTUnwrap(app.workspace).photos.compactMap(\.importBatchId)).count, 2)
    XCTAssertTrue(try XCTUnwrap(app.workspace).photos.allSatisfy { $0.cellularException != true })
  }
}

extension SyncViewTests {
  func testUploadActionsDistinguishCurrentVoyageFromGlobalPause() async throws {
    let state = workspaceWithPhotos()
    let app = try await makeSettingsApp(state)
    let voyage = state.voyages[0]
    let toggleVoyage = app.uploadToggle(for: voyage, in: state)
    let toggleGlobal = app.uploadToggle(in: state)
    toggleVoyage()
    try await awaitFeature { app.workspace?.voyages.first?.uploadsPaused == true }
    XCTAssertEqual(app.workspace?.policy.areUploadsPaused, false)
    toggleGlobal()
    try await awaitFeature { app.workspace?.policy.areUploadsPaused == true }
    var current = try XCTUnwrap(app.workspace)
    XCTAssertEqual(current.voyages.first?.uploadsPaused, true)
    app.uploadToggle(for: current.voyages[0], in: current)()
    try await awaitFeature { app.workspace?.voyages.first?.uploadsPaused != true }
    current = try XCTUnwrap(app.workspace)
    XCTAssertTrue(current.policy.areUploadsPaused)
    app.uploadToggle(in: current)()
    try await awaitFeature { app.workspace?.policy.areUploadsPaused == false }
    let persisted = try await app.store.read(accountId: state.account.id)
    XCTAssertFalse(persisted.policy.areUploadsPaused)
    XCTAssertNotEqual(persisted.voyages.first?.uploadsPaused, true)
    XCTAssertNil(app.error)
  }

  func testUnsupportedSyncAndGuestHelpDoNotEnqueueChanges() async throws {
    let state = unlockedWorkspace()
    let app = try await makeSettingsApp(state)
    app.network = .wifi(constrained: false)
    let router = SceneRouter()
    let window = try hostFeature(SyncView(), app: app, router: router)
    defer { window.isHidden = true }
    XCTAssertFalse(app.nativeSupported)
    XCTAssertFalse(app.syncing)
    app.activeAccountId = nil
    app.workspace = nil
    for view in [AnyView(SyncView()), AnyView(HelpView())] {
      let guest = try hostFeature(view, app: app, router: router)
      defer { guest.isHidden = true }
      XCTAssertFalse(router.showingSignIn)
      XCTAssertFalse(app.publicationNotifications.wrappedValue)
    }
    let saved = try await app.store.read(accountId: state.account.id)
    XCTAssertTrue(saved.operations.isEmpty)
  }

  #if DEBUG
    func testDiagnosticsRequireBothTestingModeAndPermissionFlag() async throws {
      let flags = ["--notification-permission-diagnostics"]
      let production = PublicationNotificationSettings(isUITesting: false, arguments: flags)
      let ordinary = PublicationNotificationSettings(isUITesting: true, arguments: [])
      let diagnostic = PublicationNotificationSettings(isUITesting: true, arguments: flags)
      XCTAssertFalse(production.showDiagnostics)
      XCTAssertFalse(ordinary.showDiagnostics)
      XCTAssertTrue(diagnostic.showDiagnostics)
      let app = try await makeSettingsApp(unlockedWorkspace())
      let router = SceneRouter()
      let window = try hostFeature(Form { diagnostic }, app: app, router: router)
      defer { window.isHidden = true }
      let current = NotificationPermissionDiagnostics(status: .denied)
      let readout = try hostFeature(current, app: app, router: router)
      defer { readout.isHidden = true }
      XCTAssertEqual(
        NotificationPermissionDiagnostics.label(.denied),
        "Notification authorization: 1"
      )
      XCTAssertFalse(app.publicationNotifications.wrappedValue)
      XCTAssertNil(app.error)
    }
  #endif
}
