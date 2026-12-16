import AuthenticationServices
import PinVoyagerDomain
import UIKit
import XCTest

@testable import PinVoyager
@testable import PinVoyagerData

@MainActor
private final class PresentationBrowser: BrowserAuthenticating {
  var opened: [(URL, Bool)] = []
  var action: (URL) async throws -> URL

  init(action: @escaping (URL) async throws -> URL) { self.action = action }

  func open(_ url: URL, ephemeral: Bool) async throws -> URL {
    opened.append((url, ephemeral))
    return try await action(url)
  }
}

@MainActor
final class AuthenticationPresentationTests: XCTestCase {
  private func start(_ id: UUID) -> HTTPResponse {
    response(
      201,
      "{\"attempt_id\":\"\(id)\",\"browser_start_url\":\"https://pinvoyager.com/auth/native/attempts/\(id)/start\"}"
    )
  }

  private func callback(_ transport: StubHTTP) async throws -> URL {
    let requests = await transport.requests
    let request = try XCTUnwrap(requests.first)
    let body = try XCTUnwrap(
      try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: String]
    )
    return try XCTUnwrap(
      URL(string: "pinvoyager://auth/callback?code=returned-code&state=\(body["state"]!)")
    )
  }

  func testSignInAndLinkingUseTheBrowserPreferenceAndAcceptOnlyACompletedExchange() async throws {
    for linking in [false, true] {
      let account = UUID()
      let attempt = UUID()
      let credentials = TestCredentials()
      await credentials.save(SessionCredential(accountId: account, token: "previous"))
      let transport = StubHTTP([
        start(attempt),
        response(
          200,
          "{\"session_token\":\"new-session\",\"user\":{\"id\":\"\(account)\",\"display_name\":\"traveler\"},\"identities\":[],\"idle_deadline\":\"2026-11-01T00:00:00Z\",\"absolute_deadline\":\"2026-12-01T00:00:00Z\"}"
        ),
      ])
      let auth = NativeAuthentication(
        client: APIClient(origin: try testOrigin(), transport: transport, credentials: credentials),
        credentials: credentials
      )
      let browser = PresentationBrowser { _ in try await self.callback(transport) }
      let presentation = AuthenticationPresentation(authentication: auth, browser: browser)
      var accepted = false
      let completed = await presentation.signIn(
        provider: "google",
        linkingAccountId: linking ? account : nil,
        ephemeral: true
      ) { session in
        XCTAssertTrue(presentation.busy)
        XCTAssertEqual(session.user.id, account)
        let saved = await credentials.read(accountId: account)
        XCTAssertEqual(saved?.token, "new-session")
        accepted = true
      }
      XCTAssertTrue(completed)
      XCTAssertTrue(accepted)
      XCTAssertFalse(presentation.busy)
      XCTAssertNil(presentation.error)
      XCTAssertEqual(browser.opened.first?.1, true)
      let requests = await transport.requests
      let body = try XCTUnwrap(
        try JSONSerialization.jsonObject(with: requests[0].httpBody!) as? [String: String]
      )
      XCTAssertEqual(body["mode"], linking ? "link" : "sign_in")
    }
  }

  func testCancellationClearsTheAttemptAndAConcurrentButtonPressCannotCreateAnotherFlow()
    async throws
  {
    let attempt = UUID()
    let credentials = TestCredentials()
    let transport = StubHTTP([start(attempt)])
    let auth = NativeAuthentication(
      client: APIClient(origin: try testOrigin(), transport: transport, credentials: credentials),
      credentials: credentials
    )
    let browser = PresentationBrowser { _ in throw AuthenticationError.canceled }
    let presentation = AuthenticationPresentation(authentication: auth, browser: browser)
    browser.action = { _ in
      let concurrent = await presentation.signIn(provider: "microsoft", ephemeral: false) { _ in
        XCTFail("Concurrent acceptance")
      }
      XCTAssertFalse(concurrent)
      throw ASWebAuthenticationSessionError(.canceledLogin)
    }
    let result = await presentation.signIn(provider: "google", ephemeral: false) { _ in
      XCTFail("Canceled acceptance")
    }
    XCTAssertFalse(result)
    XCTAssertFalse(presentation.busy)
    XCTAssertNil(presentation.error)
    let requests = await transport.requests
    XCTAssertEqual(requests.count, 1)
    let body = try XCTUnwrap(
      try JSONSerialization.jsonObject(with: requests[0].httpBody!) as? [String: String]
    )
    let pending = PendingAuthentication(
      id: attempt,
      state: body["state"]!,
      verifier: "unused",
      browserStartUrl: browser.opened[0].0,
      linkingAccountId: nil,
      deletionAccountId: nil
    )
    do {
      _ = try await auth.complete(try await callback(transport), pending: pending)
      XCTFail("A canceled attempt must not exchange")
    } catch is AuthenticationError {} catch { XCTFail("Unexpected error: \(error)") }
  }

  func testBrowserFailuresRemainVisibleAndTheSpinnerStops() async throws {
    let credentials = TestCredentials()
    let transport = StubHTTP([start(UUID())])
    let auth = NativeAuthentication(
      client: APIClient(origin: try testOrigin(), transport: transport, credentials: credentials),
      credentials: credentials
    )
    let browser = PresentationBrowser { _ in throw AuthenticationError.invalidAttempt }
    let presentation = AuthenticationPresentation(authentication: auth, browser: browser)
    let completed = await presentation.signIn(provider: "google", ephemeral: false) { _ in
      XCTFail("Failed acceptance")
    }
    XCTAssertFalse(completed)
    XCTAssertNotNil(presentation.error)
    XCTAssertFalse(presentation.busy)
    let invalid = await presentation.signIn(provider: "password", ephemeral: false) { _ in
      XCTFail("Unsupported provider")
    }
    XCTAssertFalse(invalid)
    XCTAssertNotNil(presentation.error)
  }

  func testACompletedExchangeStillReportsFailureWhenSavingTheLocalWorkspaceFails() async throws {
    let credentials = TestCredentials()
    let exchange = try Data(
      contentsOf: Fixtures.directory("api").appendingPathComponent("native_session_exchange.json")
    )
    let transport = StubHTTP([start(UUID()), HTTPResponse(status: 200, body: exchange)])
    let auth = NativeAuthentication(
      client: APIClient(origin: try testOrigin(), transport: transport, credentials: credentials),
      credentials: credentials
    )
    let presentation = AuthenticationPresentation(
      authentication: auth,
      browser: PresentationBrowser { _ in try await self.callback(transport) }
    )
    let completed = await presentation.signIn(provider: "google", ephemeral: false) { _ in
      throw CocoaError(.fileWriteOutOfSpace)
    }
    XCTAssertFalse(completed)
    XCTAssertFalse(presentation.busy)
    XCTAssertNotNil(presentation.error)
  }

  func testDeletionReauthenticationDeliversAPurposeBoundProofWithoutReplacingTheSession()
    async throws
  {
    let account = UUID()
    let credentials = TestCredentials()
    await credentials.save(SessionCredential(accountId: account, token: "existing-session"))
    let transport = StubHTTP([
      start(UUID()),
      response(
        200,
        "{\"proof_token\":\"deletion-proof\",\"account_id\":\"\(account)\",\"purpose\":\"account_deletion\",\"provider\":\"apple\",\"expires_at\":\"2026-11-01T00:00:00Z\"}"
      ),
    ])
    let auth = NativeAuthentication(
      client: APIClient(origin: try testOrigin(), transport: transport, credentials: credentials),
      credentials: credentials
    )
    let browser = PresentationBrowser { _ in try await self.callback(transport) }
    let presentation = AuthenticationPresentation(authentication: auth, browser: browser)
    var proof: String?
    let completed = await presentation.reauthenticate(provider: "google", accountId: account) {
      proof = $0.proofToken
    }
    XCTAssertTrue(completed)
    XCTAssertEqual(proof, "deletion-proof")
    XCTAssertEqual(browser.opened.first?.1, false)
    let saved = await credentials.read(accountId: account)
    XCTAssertEqual(saved?.token, "existing-session")
    XCTAssertFalse(presentation.busy)
  }
}

@MainActor
private final class StubAuthenticationSession: AuthenticationBrowserSession {
  var prefersEphemeralWebBrowserSession = false
  let startAction: () -> Bool

  init(start: @escaping () -> Bool) { startAction = start }

  func start() -> Bool { startAction() }
}

extension AuthenticationPresentationTests {
  func testSystemBrowserUsesItsWindowAndCompletesOnlyOnceWhenStartAndCallbacksRace() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
    let url = URL(string: "https://pinvoyager.com/start")!
    let callback = URL(string: "pinvoyager://auth/callback?code=one&state=two")!
    var created: StubAuthenticationSession?
    let browser = BrowserAuthentication(
      anchor: { window },
      factory: { _, _, complete in
        let session = StubAuthenticationSession {
          complete(callback, nil)
          complete(nil, AuthenticationError.canceled)
          return false
        }
        created = session
        return session
      }
    )
    let result = try await browser.open(url, ephemeral: true)
    XCTAssertEqual(result, callback)
    XCTAssertEqual(created?.prefersEphemeralWebBrowserSession, true)
    let anchorSession = ASWebAuthenticationSession(url: url, callbackURLScheme: "pinvoyager") {
      _,
      _ in
    }
    XCTAssertTrue(browser.presentationAnchor(for: anchorSession) === window)
    let cannotStart = BrowserAuthentication(
      anchor: { window },
      factory: { _, _, _ in
        StubAuthenticationSession { false }
      }
    )
    do {
      _ = try await cannotStart.open(url, ephemeral: false)
      XCTFail("A browser that cannot start must fail")
    } catch is AuthenticationError {} catch { XCTFail("Unexpected error: \(error)") }
    let canceled = BrowserAuthentication(
      anchor: { window },
      factory: { _, _, complete in
        StubAuthenticationSession {
          complete(nil, nil)
          return true
        }
      }
    )
    do {
      _ = try await canceled.open(url, ephemeral: false)
      XCTFail("A missing callback must report cancellation")
    } catch is AuthenticationError {} catch { XCTFail("Unexpected error: \(error)") }
  }
}

@MainActor
private final class StubAppleAuthorization: AppleAuthorizing {
  var requests: [(String, String)] = []
  var failure: (any Error)?

  func authorize(nonce: String, state: String) async throws -> AppleAuthorization {
    requests.append((nonce, state))
    if let failure { throw failure }
    return AppleAuthorization(code: "native-apple-code", state: state)
  }
}

extension AuthenticationPresentationTests {
  func testAppleUsesNativeAuthorizationAndNeverOpensTheBrowser() async throws {
    let credentials = TestCredentials()
    let transport = AppleHTTP()
    let auth = NativeAuthentication(
      client: APIClient(origin: try testOrigin(), transport: transport, credentials: credentials),
      credentials: credentials
    )
    let apple = StubAppleAuthorization()
    let browser = PresentationBrowser { _ in
      XCTFail("Apple must not open a browser"); throw AuthenticationError.invalidAttempt
    }
    let presentation = AuthenticationPresentation(
      authentication: auth,
      browser: browser,
      apple: apple
    )
    var accepted = false
    let result = await presentation.signIn(provider: "apple", ephemeral: true) { _ in
      accepted = true
    }
    XCTAssertTrue(result)
    XCTAssertTrue(accepted)
    XCTAssertEqual(apple.requests.count, 1)
    XCTAssertEqual(apple.requests[0].0, "server-nonce-with-at-least-forty-three-characters")
    XCTAssertTrue(browser.opened.isEmpty)
    apple.failure = ASAuthorizationError(.canceled)
    let canceled = await presentation.signIn(provider: "apple", ephemeral: false) { _ in
      XCTFail("Canceled authorization")
    }
    XCTAssertFalse(canceled)
    XCTAssertNil(presentation.error)
    XCTAssertFalse(presentation.busy)
  }
}

@MainActor
private final class StubAppleController: AppleAuthorizationControlling {
  var delegate: (any ASAuthorizationControllerDelegate)?
  var presentationContextProvider: (any ASAuthorizationControllerPresentationContextProviding)?
  var action: (() -> Void)?
  func performRequests() { action?() }
}

extension AuthenticationPresentationTests {
  func testSystemAppleRequestsBoundCredentialsAndIgnoresDuplicateCompletion() async throws {
    let window = UIWindow()
    let native = ASAuthorizationController(authorizationRequests: [
      ASAuthorizationAppleIDProvider().createRequest()
    ])
    let stub = StubAppleController()
    let apple = SystemAppleAuthorization(
      anchor: { window },
      factory: { request in
        XCTAssertEqual(request.nonce, "server-nonce")
        XCTAssertEqual(request.state, "app-state")
        XCTAssertEqual(request.requestedScopes, [])
        stub.action = {
          stub.delegate?.authorizationController?(
            controller: native,
            didCompleteWithError: ASAuthorizationError(.canceled)
          )
          stub.delegate?.authorizationController?(
            controller: native,
            didCompleteWithError: AuthenticationError.invalidAttempt
          )
        }
        return stub
      }
    )
    do {
      _ = try await apple.authorize(nonce: "server-nonce", state: "app-state"); XCTFail("Canceled")
    } catch let error as ASAuthorizationError { XCTAssertEqual(error.code, .canceled) }
    XCTAssertTrue(apple.presentationAnchor(for: native) === window)
    for code in [nil, Data(), Data([0xff])] as [Data?] {
      XCTAssertThrowsError(
        try SystemAppleAuthorization.credential(code: code, state: "state").get()
      )
    }
    let credential = try SystemAppleAuthorization.credential(
      code: Data("code".utf8),
      state: "state"
    ).get()
    XCTAssertEqual(credential.code, "code")
    XCTAssertEqual(credential.state, "state")
  }

  func testNativeAppleLinkAndDeletionUseTheSavedAccountAndNeverOpenBrowser() async throws {
    let account = UUID()
    let credentials = TestCredentials()
    await credentials.save(SessionCredential(accountId: account, token: "existing"))
    let apple = StubAppleAuthorization()
    let browser = PresentationBrowser { _ in
      XCTFail("Unexpected browser"); throw AuthenticationError.invalidAttempt
    }
    let proof = response(
      200,
      "{\"proof_token\":\"native-proof\",\"account_id\":\"\(account)\",\"purpose\":\"account_deletion\",\"provider\":\"apple\",\"expires_at\":\"2026-11-04T00:00:00Z\"}"
    )
    let transport = AppleHTTP(reply: proof)
    let auth = NativeAuthentication(
      client: APIClient(origin: try testOrigin(), transport: transport, credentials: credentials),
      credentials: credentials
    )
    let presentation = AuthenticationPresentation(
      authentication: auth,
      browser: browser,
      apple: apple
    )
    var accepted: String?
    let result = await presentation.reauthenticate(provider: "apple", accountId: account) {
      accepted = $0.proofToken
    }
    XCTAssertTrue(result)
    XCTAssertEqual(accepted, "native-proof")
    XCTAssertTrue(browser.opened.isEmpty)
    let linkHTTP = AppleHTTP(account: account)
    let linkAuth = NativeAuthentication(
      client: APIClient(origin: try testOrigin(), transport: linkHTTP, credentials: credentials),
      credentials: credentials
    )
    let linking = AuthenticationPresentation(
      authentication: linkAuth,
      browser: browser,
      apple: apple
    )
    let linked = await linking.signIn(
      provider: "apple",
      linkingAccountId: account,
      ephemeral: false
    ) { XCTAssertEqual($0.user.id, account) }
    XCTAssertTrue(linked)
    let request = await linkHTTP.requests[0]
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer existing")
    apple.failure = AuthenticationError.invalidAttempt
    let failed = await linking.signIn(provider: "apple", ephemeral: false) { _ in
      XCTFail("Failed authorization")
    }
    XCTAssertFalse(failed)
    XCTAssertNotNil(linking.error)
  }
}

extension AuthenticationPresentationTests {
  func testCanceledDeletionReauthenticationCanBeRetriedWithoutReplacingTheSession() async throws {
    for provider in ["apple", "google"] {
      let account = UUID()
      let credentials = TestCredentials()
      await credentials.save(SessionCredential(accountId: account, token: "existing"))
      let native = AppleHTTP(account: account)
      let web = StubHTTP([start(UUID()), start(UUID())])
      let transport: any HTTPTransport = provider == "apple" ? native : web
      let auth = NativeAuthentication(
        client: APIClient(origin: try testOrigin(), transport: transport, credentials: credentials),
        credentials: credentials
      )
      let apple = StubAppleAuthorization()
      apple.failure = AuthenticationError.canceled
      let browser = PresentationBrowser { _ in throw AuthenticationError.canceled }
      let presentation = AuthenticationPresentation(
        authentication: auth,
        browser: browser,
        apple: apple
      )
      for _ in 0..<2 {
        let accepted = await presentation.reauthenticate(provider: provider, accountId: account) {
          _ in XCTFail("Canceled reauthentication must not deliver deletion proof")
        }
        XCTAssertFalse(accepted)
        XCTAssertFalse(presentation.busy)
        XCTAssertNil(presentation.error)
      }
      let saved = await credentials.read(accountId: account)
      XCTAssertEqual(saved?.token, "existing")
      XCTAssertEqual(apple.requests.count, provider == "apple" ? 2 : 0)
      XCTAssertEqual(browser.opened.count, provider == "google" ? 2 : 0)
      let requests = provider == "apple" ? await native.requests : await web.requests
      let states = try requests.map { request in
        let payload = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody))
        let fields = try XCTUnwrap(payload as? [String: String])
        if provider == "apple" {
          XCTAssertEqual(fields["mode"], "reauth_delete")
        } else {
          XCTAssertEqual(fields["purpose"], "account_deletion")
        }
        return try XCTUnwrap(fields["state"])
      }
      XCTAssertEqual(Set(states).count, 2)
    }
  }
}

extension AuthenticationPresentationTests {
  func testSystemFactoriesPrepareSessionsWithoutStartingSignIn() throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
    let provider = BrowserAuthentication(anchor: { window })
    let url = try XCTUnwrap(URL(string: "https://example.invalid/auth"))
    let browser = BrowserAuthentication.systemFactory(url, provider) { _, _ in
      XCTFail("A prepared session should not open the browser")
    }
    let session = try XCTUnwrap(browser as? ASWebAuthenticationSession)
    XCTAssertTrue(session.presentationContextProvider === provider)
    XCTAssertTrue(provider.presentationAnchor(for: session) === window)

    let request = ASAuthorizationAppleIDProvider().createRequest()
    let controller = try XCTUnwrap(
      SystemAppleAuthorization.systemFactory(request) as? ASAuthorizationController
    )
    XCTAssertEqual(controller.authorizationRequests.count, 1)
    XCTAssertTrue(controller.authorizationRequests.first === request)
    XCTAssertNil(controller.delegate)
  }
}

extension AuthenticationPresentationTests {
  func testAppleSignInRejectsPasswordCredentialCallback() async {
    let stub = StubAppleController()
    let native = ASAuthorizationController(authorizationRequests: [
      ASAuthorizationAppleIDProvider().createRequest()
    ])
    let authorization = SystemAppleAuthorization(anchor: { UIWindow() }, factory: { _ in stub })
    stub.action = { [weak stub] in
      guard let delegate = stub?.delegate else { return XCTFail() }
      DeliverPassword(delegate, native)
    }
    do {
      _ = try await authorization.authorize(nonce: "nonce", state: "state")
      XCTFail("A password cannot authorize Apple sign-in")
    } catch {
      guard case AuthenticationError.invalidAttempt = error else {
        return XCTFail("Unexpected error: \(error)")
      }
    }
  }
}
