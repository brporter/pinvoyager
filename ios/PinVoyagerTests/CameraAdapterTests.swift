@preconcurrency import AVFoundation
import CoreLocation
import ImageIO
import PinVoyagerDomain
import UIKit
import UniformTypeIdentifiers
import XCTest

@testable import PinVoyager

private final class LocationProbe: CLLocationManager {
  var events: [String] = []
  override var location: CLLocation? { CLLocation(latitude: 10, longitude: 20) }
  override func requestWhenInUseAuthorization() { events.append("request") }
  override func startUpdatingLocation() { events.append("start") }
  override func stopUpdatingLocation() { events.append("stop") }
}

private final class CaptureProbe: CameraSession {
  var previewSession: AVCaptureSession? { nil }
  var devices: [AVCaptureInput] = []
  var targets: [AVCaptureOutput] = []
  var starts = 0
  var stops = 0
  var commits = 0
  var committed: XCTestExpectation?
  var sessionPreset: AVCaptureSession.Preset {
    get { .photo }
    set { XCTAssertEqual(newValue, .photo) }
  }
  var acceptsInput = true
  var acceptsOutput = true
  var inputs: [AVCaptureInput] { devices }
  var outputs: [AVCaptureOutput] { targets }
  var isRunning: Bool { starts > stops }
  func startRunning() { starts += 1 }
  func stopRunning() { stops += 1 }
  func beginConfiguration() {}
  func commitConfiguration() {
    commits += 1
    committed?.fulfill()
  }
  func canAddInput(_ input: AVCaptureInput) -> Bool { acceptsInput }
  func addInput(_ input: AVCaptureInput) { devices.append(input) }
  func removeInput(_ input: AVCaptureInput) { devices.removeAll { $0 === input } }
  func canAddOutput(_ output: AVCaptureOutput) -> Bool { acceptsOutput }
  func addOutput(_ output: AVCaptureOutput) { targets.append(output) }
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
      shutter: { _, flash, delegate in
        XCTAssertFalse(flash)
        delegate.finish(bytes: Data([1, 2]), error: nil)
      },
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
      shutter: { _, flash, delegate in
        XCTAssertFalse(flash)
        delegate.finish(bytes: Data([1, 2]), error: nil)
      },
      makeInput: Self.metadataInput
    )
    let controller = CameraController(engine: engine, permission: { _ in false })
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

private final class ShutterProbe: CameraPhotoOutput {
  var supportedFlashModes: [AVCaptureDevice.FlashMode] = [.off, .on]
  var settings: [AVCapturePhotoSettings] = []
  var delegates: [any AVCapturePhotoCaptureDelegate] = []

  func capturePhoto(
    with settings: AVCapturePhotoSettings,
    delegate: any AVCapturePhotoCaptureDelegate
  ) {
    self.settings.append(settings)
    delegates.append(delegate)
  }
}

extension CameraAdapterTests {
  func testFlashIsUsedOnlyWhenSupported() {
    let output = ShutterProbe()
    let delegate = StillPhotoDelegate { _ in XCTFail("The probe should not capture a photo") }
    CaptureEngine.takePhoto(output, true, delegate)
    CaptureEngine.takePhoto(output, false, delegate)
    output.supportedFlashModes = [.off]
    CaptureEngine.takePhoto(output, true, delegate)
    XCTAssertEqual(output.settings.map(\.flashMode), [.on, .off, .off])
    XCTAssertEqual(output.delegates.count, 3)
    XCTAssertTrue(output.delegates.allSatisfy { $0 === delegate })
  }

  func testEncodingRejectsUnsupportedImageTypes() throws {
    let coordinate = Coordinate(latitude: -12, longitude: 4)
    let metadata = CameraController.locationMetadata(coordinate, properties: nil)
    let gps = try XCTUnwrap(metadata[kCGImagePropertyGPSDictionary] as? [CFString: Any])
    XCTAssertEqual(gps[kCGImagePropertyGPSLatitudeRef] as? String, "S")
    XCTAssertEqual(gps[kCGImagePropertyGPSLongitudeRef] as? String, "E")
    let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).pngData { _ in }
    let source = try XCTUnwrap(CGImageSourceCreateWithData(image as CFData, nil))
    XCTAssertThrowsError(
      try CameraController.encodePhoto(
        source,
        as: UTType.plainText.identifier as CFString,
        metadata: metadata
      )
    ) { error in
      XCTAssertEqual(error as? CameraError, .unavailable)
    }
  }

  func testUsePhotoImportsBeforeDismissing() async throws {
    let controller = CameraController(permission: { _ in false })
    let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).pngData { _ in }
    controller.photo = image
    let imported = expectation(description: "Captured photo imported")
    let view = CameraView(controller: controller) { url in
      XCTAssertEqual(try Data(contentsOf: url), image)
      imported.fulfill()
    }
    view.savePhoto()
    await fulfillment(of: [imported], timeout: 2)
    XCTAssertNil(controller.error)
    view.close()
  }
}

extension CameraAdapterTests {
  func testPhotoDelegateDeliversOriginalFileData() async {
    let payload = Data([17, 16, 15])
    let result: Result<Data, any Error> = await withCheckedContinuation { continuation in
      let delegate = StillPhotoDelegate { continuation.resume(returning: $0) }
      DeliverPhoto(delegate, payload)
    }
    XCTAssertEqual(try result.get(), payload)
  }

  func testMissingCameraInput() async throws {
    let probe = CaptureProbe()
    let engine = CaptureEngine(box: CaptureSessionBox(session: probe), makeInput: { _ in nil })
    do {
      try await engine.configure()
      XCTFail("A missing camera cannot capture")
    } catch {
      XCTAssertEqual(error as? CameraError, .unavailable)
      XCTAssertTrue(probe.devices.isEmpty)
    }
    #if targetEnvironment(simulator)
      if AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) == nil {
        let hardware = CaptureEngine(box: CaptureSessionBox(session: probe))
        do {
          try await hardware.configure()
          XCTFail("A missing system camera cannot be configured")
        } catch {
          XCTAssertEqual(error as? CameraError, .unavailable)
          XCTAssertTrue(probe.devices.isEmpty)
          XCTAssertEqual(probe.commits, 2)
        }
      }
    #endif
  }
}

private enum CameraHardwareProbe: CameraHardware {
  struct CaptureInput: CameraInput {
    let device: AVCaptureDevice.Position

    init(device: AVCaptureDevice.Position) throws {
      guard device == .front else { throw CameraError.unavailable }
      self.device = device
    }
  }

  static func requestAccess(for mediaType: AVMediaType) async -> Bool {
    XCTAssertEqual(mediaType, .video)
    return false
  }

  static func `default`(
    _ type: AVCaptureDevice.DeviceType,
    for mediaType: AVMediaType?,
    position: AVCaptureDevice.Position
  ) -> AVCaptureDevice.Position? {
    XCTAssertEqual(type, .builtInWideAngleCamera)
    XCTAssertEqual(mediaType, .video)
    return position == .unspecified ? nil : position
  }
}

extension CameraAdapterTests {
  func testHardwareSelectionAndInputFailure() throws {
    let selected = try XCTUnwrap(CameraHardwareProbe.input(at: .front))
    XCTAssertEqual(selected.device, .front)
    XCTAssertNil(try CameraHardwareProbe.input(at: .unspecified))
    XCTAssertThrowsError(try CameraHardwareProbe.input(at: .back)) {
      XCTAssertEqual($0 as? CameraError, .unavailable)
    }
  }

  func testAccessDenialPreventsSessionConfiguration() async {
    let session = CaptureProbe()
    let engine = CaptureEngine(
      box: CaptureSessionBox(session: session),
      makeInput: Self.metadataInput
    )
    let camera = CameraController(engine: engine, hardware: CameraHardwareProbe.self)
    await camera.start()
    XCTAssertEqual(camera.error, CameraError.permission.localizedDescription)
    XCTAssertEqual(session.commits, 0)
    XCTAssertEqual(session.starts, 0)
  }
}
