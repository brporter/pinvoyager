@preconcurrency import AVFoundation
import CoreLocation
import PinVoyagerData
import PinVoyagerDomain
import SwiftUI
import XCTest

@testable import PinVoyager

private actor InteractiveCapture: PhotoCapturing {
  nonisolated let box = CaptureSessionBox()
  let bytes: Data
  var flashes: [Bool] = []
  var starts = 0
  var stops = 0

  init(_ bytes: Data) { self.bytes = bytes }

  func configure() {}
  func start() { starts += 1 }
  func stop() { stops += 1 }
  func flip() throws { throw CameraError.unavailable }

  func capture(flash: Bool) -> Data {
    flashes.append(flash)
    return bytes
  }
}

@MainActor
private final class InteractiveLocation: CameraLocationProviding {
  var current: CLLocation?
  var starts = 0
  func start() { starts += 1 }
  func stop() {}
}

@MainActor
final class MediaInteractionTests: XCTestCase {
  private func imageData() -> Data {
    UIGraphicsImageRenderer(size: CGSize(width: 24, height: 16)).pngData { context in
      UIColor.systemBlue.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 24, height: 16))
    }
  }

  private func model(_ transport: StubHTTP) throws -> AppModel {
    let directory = try temporaryDirectory()
    addTeardownBlock { try FileManager.default.removeItem(at: directory) }
    let credentials = TestCredentials()
    return AppModel(
      store: try CoreDataWorkspaceStore(url: nil),
      client: APIClient(origin: try testOrigin(), transport: transport, credentials: credentials),
      credentials: credentials,
      vault: try FileVault(root: directory)
    )
  }

  private func mount<V: View>(_ root: V) throws -> UIWindow {
    let scene = try XCTUnwrap(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    )
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIHostingController(rootView: root)
    window.isHidden = false
    window.layoutIfNeeded()
    return window
  }

  private func waitUntil(
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: () async -> Bool
  ) async throws {
    for _ in 0..<200 {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTFail("The hosted view did not reach the expected state", file: file, line: line)
  }

  private func zoomView(in view: UIView) -> UIScrollView? {
    if let scroll = view as? UIScrollView, scroll.delegate is ZoomablePhoto.Coordinator {
      return scroll
    }
    for child in view.subviews {
      if let result = zoomView(in: child) { return result }
    }
    return nil
  }

  func testCameraStartsWhenPresentedAndStopsAfterDismissal() async throws {
    let capture = InteractiveCapture(imageData())
    let location = InteractiveLocation()
    let camera = CameraController(engine: capture, location: location, permission: { _ in true })
    let window = try mount(CameraView(controller: camera) { _ in XCTFail("Unexpected import") })
    defer { window.isHidden = true }
    try await waitUntil { await capture.starts > 0 }
    camera.includeLocation = true
    try await waitUntil { location.starts > 0 }
    camera.flash = true
    await camera.takePhoto()
    XCTAssertNotNil(camera.photo)
    let flashes = await capture.flashes
    XCTAssertEqual(flashes, [true])
    XCTAssertFalse(camera.locationIncluded)
    await camera.flip()
    XCTAssertEqual(camera.error, CameraError.unavailable.localizedDescription)
    window.layoutIfNeeded()
    window.rootViewController = nil
    try await waitUntil { await capture.stops > 0 }
  }

  func testCameraReviewAndFailureStatesDoNotImportWithoutConsent() throws {
    let bytes = imageData()
    for (photo, working, error) in [
      (nil, false, CameraError.unavailable.localizedDescription),
      (nil, true, nil),
      (bytes, true, nil),
      (bytes, false, "Could not import"),
    ] as [(Data?, Bool, String?)] {
      let controller = CameraController(
        engine: InteractiveCapture(bytes),
        location: InteractiveLocation(),
        permission: { _ in true }
      )
      controller.photo = photo
      controller.working = working
      controller.error = error
      let window = try mount(
        CameraView(controller: controller) { _ in XCTFail("Unexpected import") }
      )
      defer { window.isHidden = true }
      XCTAssertGreaterThan(try XCTUnwrap(window.rootViewController?.view.bounds.height), 0)
      XCTAssertEqual(controller.photo, photo)
      XCTAssertEqual(controller.working, working)
      XCTAssertEqual(controller.error, error)
    }
  }

  func testInvalidCoordinateIsRejectedBeforeWritingAndFailedImportRemovesTemporaryFile()
    async throws
  {
    XCTAssertThrowsError(
      try CameraController.attachLocation(Coordinate(latitude: 92, longitude: 0), to: imageData())
    )
    let camera = CameraController(permission: { _ in false })
    await camera.start()
    XCTAssertEqual(camera.error, CameraError.permission.localizedDescription)
    camera.photo = Data("unknown format".utf8)
    var temporaryURL: URL?
    let saved = await camera.save { url in
      temporaryURL = url
      XCTAssertEqual(url.pathExtension, "jpg")
      XCTAssertEqual(try Data(contentsOf: url), camera.photo)
      throw CocoaError(.fileReadCorruptFile)
    }
    XCTAssertFalse(saved)
    let path = try XCTUnwrap(temporaryURL?.path)
    XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    XCTAssertNotNil(camera.photo)
    await camera.stop()
  }

  func testFullSizeLocalPhotoSupportsZoomAndClearsOnAccountRemoval() async throws {
    let model = try model(StubHTTP([]))
    let state = workspaceWithPhotos()
    let photo = state.photos[0]
    let source = try XCTUnwrap(photo.source)
    let vault = try XCTUnwrap(model.vault)
    try await vault.write(
      imageData(),
      relativePath: source.relativePath,
      accountId: state.account.id
    )
    model.workspace = state
    model.activeAccountId = state.account.id
    var changes: [Bool] = []
    let window = try mount(
      LocalPhotoImage(photo: photo, fullSize: true, onZoomChanged: { changes.append($0) })
        .environment(model)
    )
    defer { window.isHidden = true }
    try await waitUntil { self.zoomView(in: window) != nil }
    let scroll = try XCTUnwrap(zoomView(in: window))
    let coordinator = try XCTUnwrap(scroll.delegate as? ZoomablePhoto.Coordinator)
    XCTAssertNotNil(coordinator.imageView?.image)
    XCTAssertEqual(scroll.minimumZoomScale, 1)
    XCTAssertEqual(scroll.maximumZoomScale, 5)
    scroll.layoutIfNeeded()
    scroll.setZoomScale(2, animated: false)
    coordinator.scrollViewDidZoom(scroll)
    XCTAssertEqual(changes.first, true)
    XCTAssertTrue(model.downloadingPhotos.isEmpty)
    model.activeAccountId = nil
    model.workspace = nil
    try await waitUntil { self.zoomView(in: window) == nil }
    XCTAssertNil(model.error)
  }

  func testMissingOfflineVariantKeepsRecordAndReportsFailure() async throws {
    for fullSize in [true, false] {
      let model = try model(StubHTTP([]))
      var state = workspaceWithPhotos(remote: true)
      state.photos[0].source = nil
      state.photos[0].offlineCopy = OfflinePhotoCopy(
        revision: "7",
        variants: ["thumb": "downloads/thumb.webp", "display": "downloads/display.webp"],
        byteCount: 2
      )
      model.workspace = state
      model.activeAccountId = state.account.id
      let window = try mount(
        LocalPhotoImage(photo: state.photos[0], fullSize: fullSize).environment(model)
      )
      defer { window.isHidden = true }
      try await waitUntil { model.error != nil }
      XCTAssertEqual(model.workspace?.photos.first, state.photos.first)
      XCTAssertTrue(model.error?.contains("kept") == true)
    }
  }

  func testRemoteImageLoadsOnceOnlineAndNoLongerRequestsImagesOffline() async throws {
    let transport = StubHTTP([HTTPResponse(status: 200, body: imageData())])
    let model = try model(transport)
    let path = "/api/photos/\(UUID())/thumb"
    let window = try mount(RemoteImage(path: path).environment(model))
    defer { window.isHidden = true }
    try await waitUntil { await transport.requests.count == 1 }
    let requests = await transport.requests
    XCTAssertEqual(requests.first?.url?.path, path)
    XCTAssertNil(requests.first?.value(forHTTPHeaderField: "Authorization"))
    model.changeNetwork(.offline)
    window.layoutIfNeeded()
    let offline = try mount(RemoteImage(path: path).environment(model))
    defer { offline.isHidden = true }
    await Task.yield()
    let offlineRequests = await transport.requests
    XCTAssertEqual(offlineRequests.count, 1)
  }
}

extension MediaInteractionTests {
  func testPreviewRejectsAStaleAccountAfterReadingTheFile() async throws {
    let model = try model(StubHTTP([]))
    let state = workspaceWithPhotos()
    let vault = try XCTUnwrap(model.vault)
    let path = "previews/thumbnail.png"
    try await vault.write(imageData(), relativePath: path, accountId: state.account.id)
    model.workspace = state
    model.activeAccountId = state.account.id
    let loaded = try await LocalPhotoImage.load(
      path,
      accountId: state.account.id,
      vault: vault,
      model: model
    )
    let image = try XCTUnwrap(loaded)
    let thumbnail = LocalPhotoImage(photo: state.photos[0])
    let renderer = ImageRenderer(
      content: thumbnail.content(image, model: model).frame(width: 24, height: 16)
    )
    XCTAssertEqual(renderer.uiImage?.size, CGSize(width: 24, height: 16))

    model.activeAccountId = UUID()
    let stale = try await LocalPhotoImage.load(
      path,
      accountId: state.account.id,
      vault: vault,
      model: model
    )
    XCTAssertNil(stale)
  }

  func testZoomRequestsMissingFullSizeCopyOnlyOnce() async throws {
    let model = try model(StubHTTP([]))
    var state = workspaceWithPhotos(remote: true)
    let path = "downloads/display.png"
    state.photos[0].source = nil
    state.photos[0].offlineCopy = OfflinePhotoCopy(
      revision: "7",
      variants: ["display": path],
      byteCount: 2
    )
    let vault = try XCTUnwrap(model.vault)
    try await vault.write(imageData(), relativePath: path, accountId: state.account.id)
    model.activeAccountId = state.account.id
    model.workspace = state
    let window = try mount(
      LocalPhotoImage(photo: state.photos[0], fullSize: true, selected: false).environment(model)
    )
    defer { window.isHidden = true }
    try await waitUntil { self.zoomView(in: window) != nil }
    let scroll = try XCTUnwrap(zoomView(in: window))
    let coordinator = try XCTUnwrap(scroll.delegate as? ZoomablePhoto.Coordinator)
    scroll.layoutIfNeeded()
    scroll.setZoomScale(2, animated: false)
    coordinator.scrollViewDidZoom(scroll)
    // The store has no account, so the requested download cannot continue.
    try await waitUntil { model.error != nil }
    XCTAssertTrue(model.downloadingPhotos.isEmpty)
    model.error = nil
    coordinator.scrollViewDidZoom(scroll)
    await Task.yield()
    XCTAssertNil(model.error)
  }
}
