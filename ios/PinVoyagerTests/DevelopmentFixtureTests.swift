#if DEBUG
  import PinVoyagerData
  import PinVoyagerDomain
  import UIKit
  import XCTest

  @testable import PinVoyager

  @MainActor
  final class DevelopmentFixtureTests: XCTestCase {
    private func app(_ environment: [String: String] = [:]) throws -> AppModel {
      let root = try temporaryDirectory()
      addTeardownBlock { try FileManager.default.removeItem(at: root) }
      let credentials = TestCredentials()
      return AppModel(
        store: try CoreDataWorkspaceStore(url: nil),
        client: APIClient(
          origin: try testOrigin(),
          transport: DevelopmentTransport(environment: environment),
          credentials: credentials
        ),
        credentials: credentials,
        vault: try FileVault(root: root),
        deletionRecovery: MemoryDeletionRecovery()
      )
    }

    private func json<T: Encodable>(_ value: T) throws -> String {
      String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    func testExactRequestsOverrideWildcardAndUnknownPathsStayOffline() async throws {
      let raw = try json([
        "/api/photos/*": ["status": "403", "body": Data("denied".utf8).base64EncodedString()],
        "/api/photos/one": [
          "status": "200", "body": Data("image".utf8).base64EncodedString(),
          "header.etag": "version", "ignored": "private",
        ],
      ])
      let transport = DevelopmentTransport(environment: ["PINVOYAGER_TEST_RESPONSES": raw])
      func get(_ path: String) async throws -> HTTPResponse {
        let url = try XCTUnwrap(URL(string: "https://example.invalid" + path))
        return try await transport.send(URLRequest(url: url))
      }
      let exact = try await get("/api/photos/ONE?query=ignored")
      XCTAssertEqual(exact.status, 200)
      XCTAssertEqual(exact.headers, ["etag": "version"])
      XCTAssertEqual(exact.body, Data("image".utf8))
      let wildcard = try await get("/api/photos/another")
      XCTAssertEqual(wildcard.status, 403)
      XCTAssertEqual(wildcard.body, Data("denied".utf8))
      for path in ["/api/client-capabilities", "/api/photosibling"] {
        let missing = try await get(path)
        XCTAssertEqual(missing.status, 404)
      }
      let page = try await get("/api/voyages")
      let decoded = try APIJSON.decoder().decode(VoyagePage.self, from: page.body)
      XCTAssertTrue(decoded.voyages.isEmpty)
      XCTAssertNil(decoded.nextBefore)
    }

    func testSeedingRestoresWorkspaceAndAccountSpecificData() async throws {
      let state = workspaceWithPhotos(remote: true)
      let id = state.account.id
      let deletion = UUID()
      let directory = Fixtures.directory("api")
      func reply(_ name: String) throws -> [String: String] {
        let data = try Data(contentsOf: directory.appendingPathComponent(name + ".json"))
        return ["status": "200", "body": data.base64EncodedString()]
      }
      let env = [
        "PINVOYAGER_TEST_WORKSPACE": try json(state),
        "PINVOYAGER_TEST_IDENTITIES": #"[{"provider":"apple","linked_at":"a","last_seen_at":"b"}]"#,
        "PINVOYAGER_TEST_DELETIONS":
          """
        [{"id":"\(deletion)","accountId":"\(id)","status":"prepared",
        "statusCapability":"fixture","expiresAt":42}]
        """,
        "PINVOYAGER_TEST_RESPONSES": try json([
          "/api/client-capabilities": reply("native_capabilities"),
          "/api/voyages": reply("voyage_list"),
        ]),
      ]
      let model = try app(env)
      try await DevelopmentFixtures.seed(model, args: ["--signed-in-fixture"], environment: env)
      let saved = try await model.store.accountIds()
      XCTAssertEqual(saved, [id])
      XCTAssertEqual(model.activeAccountId, id)
      XCTAssertEqual(model.workspace?.voyages.map(\.id), state.voyages.map(\.id))
      XCTAssertEqual(model.identities.map(\.provider), ["apple"])
      XCTAssertEqual(model.pendingDeletions.map(\.id), [deletion])
      XCTAssertTrue(model.nativeAuthenticationAvailable)
      XCTAssertTrue(model.nativeSupported)
      XCTAssertFalse(model.discover.isEmpty)
      let session = try await model.credentials.read(accountId: id)
      XCTAssertEqual(session?.accountId, id)
    }

    func testPopulatedOfflineFixtureImportsARealPhotoIntoTheVault() async throws {
      let model = try app()
      try await DevelopmentFixtures.seed(
        model,
        args: ["--offline-fixture", "--signed-in-fixture", "--populated-fixture"],
        environment: [:]
      )
      XCTAssertTrue(model.offline)
      XCTAssertTrue(model.signedIn)
      let state = try XCTUnwrap(model.workspace)
      let photo = try XCTUnwrap(state.photos.first)
      XCTAssertEqual(photo.voyageId, state.voyages.first?.id)
      let source = try XCTUnwrap(photo.source)
      let vault = try XCTUnwrap(model.vault)
      let data = try await vault.read(source.relativePath, accountId: state.account.id)
      XCTAssertEqual(Int64(data.count), source.byteCount)
      XCTAssertNotNil(UIImage(data: data))
    }

    func testGuestCameraUsesSuppliedBytesAndNeverInventsALocation() async throws {
      let model = try app()
      let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { context in
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
      }
      try await DevelopmentFixtures.seed(
        model,
        args: [],
        environment: ["PINVOYAGER_TEST_CAMERA": image.base64EncodedString()]
      )
      XCTAssertNil(model.activeAccountId)
      let camera = model.makeCamera()
      await camera.start()
      camera.includeLocation = true
      camera.updateLocation()
      await camera.flip()
      await camera.takePhoto()
      XCTAssertNil(camera.error)
      XCTAssertEqual(camera.photo, image)
      XCTAssertFalse(camera.locationIncluded)
      await camera.stop()
    }
  }
#endif
