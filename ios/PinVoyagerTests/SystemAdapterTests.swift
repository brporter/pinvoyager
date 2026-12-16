import BackgroundTasks
import PinVoyagerData
import PinVoyagerDomain
import UserNotifications
import XCTest

@testable import PinVoyager

private struct NotificationProbe: NotificationService {
  struct Settings: NotificationSettingsReading {
    let authorizationStatus: UNAuthorizationStatus
  }

  struct Delivered: DeliveredNotificationReading {
    var request: UNNotificationRequest {
      UNNotificationRequest(
        identifier: "sent",
        content: UNMutableNotificationContent(),
        trigger: nil
      )
    }
  }

  let permission: Result<Bool, URLError>
  let pendingRemoved: XCTestExpectation
  let deliveredRemoved: XCTestExpectation

  func notificationSettings() async -> Settings { Settings(authorizationStatus: .authorized) }

  func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
    XCTAssertEqual(options, [.alert, .sound])
    return try permission.get()
  }

  func pendingNotificationRequests() async -> [UNNotificationRequest] {
    [
      UNNotificationRequest(
        identifier: "queued",
        content: UNMutableNotificationContent(),
        trigger: nil
      )
    ]
  }

  func deliveredNotifications() async -> [Delivered] {
    [Delivered()]
  }

  func add(_ request: UNNotificationRequest) async throws {
    XCTAssertEqual(request.identifier, "new")
    XCTAssertEqual(request.content.title, "Published")
    XCTAssertEqual(request.content.body, "Voyage")
    XCTAssertNotNil(request.content.sound)
    XCTAssertNil(request.trigger)
  }

  func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
    XCTAssertEqual(identifiers, ["old"])
    pendingRemoved.fulfill()
  }

  func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
    XCTAssertEqual(identifiers, ["old"])
    deliveredRemoved.fulfill()
  }
}

private final class PreparationProbe: PreparationTask {
  let completed: XCTestExpectation
  let expires: Bool
  var expirationHandler: (() -> Void)? {
    get { nil }
    set { if expires { newValue?() } }
  }

  init(completed: XCTestExpectation, expires: Bool) {
    self.completed = completed
    self.expires = expires
  }

  func setTaskCompleted(success: Bool) {
    XCTAssertEqual(success, !expires)
    completed.fulfill()
  }
}

@MainActor
final class SystemAdapterTests: XCTestCase {
  func testNotificationAdapter() async throws {
    let pending = expectation(description: "Pending notice removed")
    let delivered = expectation(description: "Delivered notice removed")
    let center = SystemNotificationCenter(
      NotificationProbe(
        permission: .success(true),
        pendingRemoved: pending,
        deliveredRemoved: delivered
      )
    )
    let permission = try await center.requestPermission()
    XCTAssertTrue(permission)
    let queued = await center.pendingIds()
    let sent = await center.deliveredIds()
    let status = await center.status()
    XCTAssertEqual(queued, ["queued"])
    XCTAssertEqual(sent, ["sent"])
    XCTAssertEqual(status, .authorized)
    try await center.add(PublicationNotice(identifier: "new", title: "Published", body: "Voyage"))
    await center.remove("old")
    await fulfillment(of: [pending, delivered], timeout: 1)

    let failed = SystemNotificationCenter(
      NotificationProbe(
        permission: .failure(URLError(.cancelled)),
        pendingRemoved: pending,
        deliveredRemoved: delivered
      )
    )
    do {
      _ = try await failed.requestPermission()
      XCTFail("Expected authorization failure")
    } catch let error as URLError {
      XCTAssertEqual(error.code, .cancelled)
    }
  }

  func testPreparationPolicyAndExpiry() async {
    let delegate = AppDelegate()
    delegate.bootstrap = AppBootstrap(makeStore: { _ in throw URLError(.cancelled) })
    delegate.schedulePreparation()
    var policy = SyncPolicy()
    policy.backgroundPreparation = false
    delegate.schedulePreparation(policy: policy) { _ in XCTFail("Disabled by policy") }
    policy.backgroundPreparation = true
    var submitted = 0
    delegate.schedulePreparation(policy: policy) { request in
      XCTAssertEqual(request.identifier, "com.pinvoyager.app.sync")
      XCTAssertTrue(request.requiresNetworkConnectivity)
      XCTAssertFalse(request.requiresExternalPower)
      submitted += 1
      throw URLError(.cancelled)
    }
    XCTAssertEqual(submitted, 1)
    for expires in [true, false] {
      let done = expectation(description: "Background task acknowledged")
      delegate.preparationHandler(PreparationProbe(completed: done, expires: expires))
      await fulfillment(of: [done], timeout: 3)
    }
  }

  func testBackgroundTransferBatch() async {
    let driver = SystemTransferDriver()
    let identifier = TransferSession(accountId: UUID(), generation: 0).identifier
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let done = expectation(description: "Reconnected batch completed")
    let configure: (String, SyncPolicy) -> Void = driver.configure
    configure(identifier, SyncPolicy())
    driver.reconnect(identifier) { done.fulfill() }
    driver.transferDelegate(identifier).urlSessionDidFinishEvents(forBackgroundURLSession: session)
    await fulfillment(of: [done], timeout: 3)
  }
}

extension SystemAdapterTests {
  func testTransferHeadersKeepOneValueForEquivalentTextKeys() {
    let headers = TransferDelegate.responseHeaders([1: "numeric", "1": "text", "Retry-After": 5])
    XCTAssertEqual(headers.count, 2)
    XCTAssertEqual(headers["Retry-After"], "5")
    XCTAssertTrue(["numeric", "text"].contains(headers["1"] ?? ""))
  }

  func testEnvironmentUsesDefaultOriginsAndRestoresSelectedAccount() throws {
    let suite = "com.pinvoyager.tests.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let account = UUID()
    defaults.set(account.uuidString, forKey: "activeAccountId")
    let environment = try AppEnvironment.system(
      testing: true,
      bundle: Bundle(for: XCTestCase.self),
      defaults: defaults
    )
    XCTAssertEqual(environment.activeAccountId, account)
    XCTAssertEqual(environment.apiURL.absoluteString, "https://pinvoyager.com")
    XCTAssertEqual(environment.webURL, environment.apiURL)
  }
}

extension SystemAdapterTests {
  @MainActor
  func testForegroundSyncNotificationPresentation() async {
    let delegate = AppDelegate()
    let options: UNNotificationPresentationOptions = await withCheckedContinuation { continuation in
      PresentNotification(delegate) { @Sendable options in continuation.resume(returning: options) }
    }
    XCTAssertEqual(options, [.banner, .list, .sound])
  }
}
