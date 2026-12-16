import Foundation
import PinVoyagerData
import PinVoyagerDomain
import XCTest

@testable import PinVoyager

@MainActor
final class TransferLifecycleTests: XCTestCase {
  func testReconnectAcknowledgesUnknownSessionsWithoutOpeningOne() {
    let driver = SystemTransferDriver()
    var calls = 0
    driver.reconnect("not-a-transfer-session") { calls += 1 }
    XCTAssertEqual(calls, 1)
  }

  func testRegisteredWakeHandlersWaitForEveryCallbackIncludingFailedCheckpoints() async {
    let descriptor = TransferDescriptor(accountId: UUID(), generation: 2, operationId: UUID())
    let identifier = descriptor.sessionIdentifier
    let driver = SystemTransferDriver()
    await driver.configure(sessionIdentifier: identifier, policy: SyncPolicy())
    var events: [String] = []
    driver.reconnect(identifier) { events.append("first") }
    driver.reconnect(identifier) { events.append("second") }
    driver.onCompletion = { transfer in
      XCTAssertEqual(transfer.descriptor, descriptor)
      await MainActor.run { events.append("checkpoint") }
      throw URLError(.cannotWriteToFile)
    }
    driver.completed(descriptor, identifier: identifier)
    XCTAssertTrue(events.isEmpty)
    async let first: Void = driver.finishEvents(identifier)
    async let second: Void = driver.finishEvents(identifier)
    _ = await (first, second)
    XCTAssertEqual(events, ["checkpoint", "first", "second"])
    await driver.cancel(sessionIdentifier: identifier)
  }

  func testDelegateCompletesBackgroundBatchAfterDeliveringEmptyResponseEvidence() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let task = session.dataTask(with: URL(string: "https://example.invalid/fixture")!)
    let descriptor = TransferDescriptor(accountId: UUID(), generation: 7, operationId: UUID())
    task.taskDescription = descriptor.rawValue
    let evidence = TransferEvidenceFiles(root: directory)
    let done = expectation(description: "Completion precedes batch delivery")
    var events: [String] = []
    let delegate = TransferDelegate(
      evidence: evidence,
      completed: { result in
        XCTAssertEqual(result.descriptor, descriptor)
        XCTAssertNil(result.response)
        events.append("completion")
      },
      finished: {
        events.append("finished")
        done.fulfill()
      }
    )
    delegate.urlSession(session, dataTask: task, didReceive: Data())
    delegate.urlSession(session, task: task, didCompleteWithError: nil)
    delegate.urlSessionDidFinishEvents(forBackgroundURLSession: session)
    await fulfillment(of: [done], timeout: 3)
    XCTAssertEqual(events, ["completion", "finished"])
    let pending = try evidence.completions(sessionIdentifier: descriptor.sessionIdentifier)
    XCTAssertEqual(pending.map(\.descriptor), [descriptor])
    XCTAssertNil(pending.first?.response)
    XCTAssertNil(pending.first?.transportError)
  }
}
