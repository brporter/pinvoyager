@preconcurrency import AVFoundation
import CoreLocation
import XCTest

@testable import PinVoyager

private final class LocationProbe: CLLocationManager {
  var events: [String] = []
  override var location: CLLocation? { CLLocation(latitude: 10, longitude: 20) }
  override func requestWhenInUseAuthorization() { events.append("request") }
  override func startUpdatingLocation() { events.append("start") }
  override func stopUpdatingLocation() { events.append("stop") }
}

private final class CaptureProbe: AVCaptureSession {
  var devices: [AVCaptureInput] = []
  var targets: [AVCaptureOutput] = []
  var starts = 0
  var stops = 0
  var commits = 0
  var committed: XCTestExpectation?
  override var sessionPreset: AVCaptureSession.Preset {
    get { .photo }
    set { XCTAssertEqual(newValue, .photo) }
  }
  var acceptsInput = true
  var acceptsOutput = true
  override var inputs: [AVCaptureInput] { devices }
  override var outputs: [AVCaptureOutput] { targets }
  override var isRunning: Bool { starts > stops }
  override func startRunning() { starts += 1 }
  override func stopRunning() { stops += 1 }
  override func beginConfiguration() {}
  override func commitConfiguration() {
    commits += 1
    committed?.fulfill()
  }
  override func canAddInput(_ input: AVCaptureInput) -> Bool { acceptsInput }
  override func addInput(_ input: AVCaptureInput) { devices.append(input) }
  override func removeInput(_ input: AVCaptureInput) { devices.removeAll { $0 === input } }
  override func canAddOutput(_ output: AVCaptureOutput) -> Bool { acceptsOutput }
  override func addOutput(_ output: AVCaptureOutput) { targets.append(output) }
}

private final class OutputProbe: AVCapturePhotoOutput {
  override func capturePhoto(
    with settings: AVCapturePhotoSettings,
    delegate: any AVCapturePhotoCaptureDelegate
  ) {
    guard let delegate = delegate as? StillPhotoDelegate else { return XCTFail("Missing delegate") }
    delegate.finish(bytes: Data([1, 2]), error: nil)
  }
}

@MainActor
final class CameraAdapterTests: XCTestCase {
  nonisolated private static func metadataInput(
    _ position: AVCaptureDevice.Position
  ) throws -> AVCaptureInput {
    let entry: [CFString: Any] = [
      kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier:
        "mdta/com.pinvoyager.position",
      kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType: kCMMetadataBaseDataType_UTF8,
    ]
    var description: CMMetadataFormatDescription?
    let status = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
      allocator: nil,
      metadataType: kCMMetadataFormatType_Boxed,
      metadataSpecifications: [entry] as CFArray,
      formatDescriptionOut: &description
    )
    XCTAssertEqual(status, noErr)
    return AVCaptureMetadataInput(
      formatDescription: try XCTUnwrap(description),
      clock: CMClockGetHostTimeClock()
    )
  }

  func testLocationLifecycle() {
    let probe = LocationProbe()
    let location = CameraLocation(manager: probe)
    XCTAssertEqual(probe.desiredAccuracy, kCLLocationAccuracyHundredMeters)
    XCTAssertTrue(probe.delegate === location)
    location.start()
    XCTAssertEqual(location.current?.coordinate.latitude, 10)
    location.stop()
    XCTAssertEqual(probe.events, ["request", "start", "stop"])
  }

  func testSessionAndShutter() async throws {
    let probe = CaptureProbe()
    let engine = CaptureEngine(
      box: CaptureSessionBox(session: probe),
      output: OutputProbe(),
      makeInput: Self.metadataInput
    )
    try await engine.configure()
    XCTAssertEqual(probe.devices.count, 1)
    let original = try XCTUnwrap(probe.devices.first)
    try await engine.flip()
    XCTAssertEqual(probe.devices.count, 1)
    XCTAssertFalse(probe.devices.first === original)
    XCTAssertEqual(probe.targets.count, 1)
    XCTAssertEqual(probe.commits, 2)
    await engine.start()
    await engine.start()
    XCTAssertEqual(probe.starts, 1)
    let photo = try await engine.capture(flash: false)
    XCTAssertEqual(photo, Data([1, 2]))
    await engine.stop()
    await engine.stop()
    XCTAssertEqual(probe.stops, 1)
  }

  func testRejectedConfiguration() async {
    for acceptsInput in [true, false] {
      let probe = CaptureProbe()
      probe.acceptsInput = acceptsInput
      probe.acceptsOutput = false
      let engine = CaptureEngine(
        box: CaptureSessionBox(session: probe),
        makeInput: Self.metadataInput
      )
      do {
        try await engine.configure()
        XCTFail("Expected rejection")
      } catch {
        XCTAssertEqual(error as? CameraError, .unavailable)
      }
      XCTAssertEqual(probe.commits, 1)
      XCTAssertTrue(probe.targets.isEmpty)
    }
  }

  func testPhotoFailures() {
    let failed = StillPhotoDelegate { result in
      guard case .failure(let error) = result else { return XCTFail() }
      XCTAssertEqual(error as? URLError, URLError(.cancelled))
    }
    failed.finish(bytes: Data(), error: URLError(.cancelled))
    let missing = StillPhotoDelegate { result in
      guard case .failure(let error) = result else { return XCTFail() }
      XCTAssertEqual(error as? CameraError, .unavailable)
    }
    missing.finish(bytes: nil, error: nil)
  }

  func testPreviewActions() async throws {
    let probe = CaptureProbe()
    let engine = CaptureEngine(
      box: CaptureSessionBox(session: probe),
      output: OutputProbe(),
      makeInput: Self.metadataInput
    )
    let controller = CameraController(engine: engine, permission: { false })
    let view = CameraView(controller: controller) { _ in XCTFail() }
    let committed = expectation(description: "Switched input")
    probe.committed = committed
    view.flip()
    await fulfillment(of: [committed], timeout: 2)
    view.takePhoto()
    for _ in 0..<100 where controller.photo == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(controller.photo, Data([1, 2]))
    XCTAssertEqual(probe.commits, 1)
    controller.error = "Retry"
    view.retake()
    XCTAssertNil(controller.photo)
    XCTAssertNil(controller.error)
  }
}
