import SwiftUI
import UIKit
import XCTest

@testable import PinVoyager

@MainActor
final class PhotoZoomTests: XCTestCase {
  func testZoomRequestsHigherResolutionOnlyOnce() {
    let coordinator = ZoomablePhoto.Coordinator()
    var requests = 0
    var zoomStates: [Bool] = []
    coordinator.onZoomChanged = { zoomStates.append($0) }
    coordinator.onZoom = { requests += 1 }
    let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
    let image = UIImageView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
    scroll.addSubview(image)
    scroll.contentSize = image.bounds.size
    scroll.delegate = coordinator
    coordinator.imageView = image
    scroll.minimumZoomScale = 1
    scroll.maximumZoomScale = 5
    scroll.zoomScale = 1
    coordinator.scrollViewDidZoom(scroll)
    XCTAssertEqual(requests, 0)
    scroll.zoomScale = 2
    coordinator.scrollViewDidZoom(scroll)
    coordinator.scrollViewDidZoom(scroll)
    XCTAssertEqual(requests, 1)
    XCTAssertEqual(zoomStates, [true])
    scroll.zoomScale = 1
    coordinator.scrollViewDidZoom(scroll)
    XCTAssertEqual(zoomStates, [true, false])
  }
}

extension PhotoZoomTests {
  private func restored<View: UIView>(_ view: View) throws -> View {
    let archive = try NSKeyedArchiver.archivedData(
      withRootObject: view,
      requiringSecureCoding: false
    )
    let decoder = try NSKeyedUnarchiver(forReadingFrom: archive)
    defer { decoder.finishDecoding() }
    decoder.requiresSecureCoding = false
    return try XCTUnwrap(decoder.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? View)
  }

  func testPhotoAndWindowProbeArchiveRestoration() throws {
    let frame = CGRect(x: 0, y: 0, width: 180, height: 120)
    let scroll = try restored(PhotoScrollView(frame: frame))
    scroll.layoutSubviews()
    XCTAssertTrue(scroll.photo.superview === scroll)
    XCTAssertEqual(scroll.photo.frame, scroll.bounds)
    let zoom = ZoomablePhoto(image: UIImage())
    XCTAssertFalse(zoom.resetZoom)

    let context = WindowContext()
    let probe = try restored(WindowProbe(windowContext: context))
    XCTAssertFalse(probe.isUserInteractionEnabled)
    probe.windowContext = context
    let window = UIWindow(frame: frame)
    window.addSubview(probe)
    XCTAssertTrue(context.window === window)
    probe.removeFromSuperview()
    XCTAssertNil(context.window)
  }
}
