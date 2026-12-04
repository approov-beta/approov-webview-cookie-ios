//
// MIT License
//
// Copyright (c) 2016-present, Approov Ltd.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files
// (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge,
// publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so,
// subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
// MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR
// ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH
// THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

import XCTest
import WebKit
@_spi(ApproovInternal) @testable import ApproovWebViewCookie

// WebKit's cookie store can pause for seconds inside the test process, more on CI runners. The tests therefore count
// cookie writes and provider calls and move a clock of their own. They never assert how long something took.

/// An unsigned JWS with these claims. The publisher reads claims and never verifies.
func jws(_ claims: [String: Any]) -> String {
    func b64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    let body = try! JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
    return "\(b64url(Data(#"{"alg":"ES256"}"#.utf8))).\(b64url(body)).sig"
}

/// The `bind` claim of a JWT, or nil.
func bind(of token: String?) -> String? {
    token.flatMap(ApproovCookiePublisher.claims(of:))?["bind"] as? String
}

/// The publisher's clock. It does not run by itself.
final class TestClock {
    private var value: TimeInterval = 1000
    private let lock = NSLock()
    var now: TimeInterval { lock.lock(); defer { lock.unlock() }; return value }
    func advance(_ seconds: TimeInterval) { lock.lock(); value += seconds; lock.unlock() }
}

/// Stands in for the Approov SDK: every call returns a new JWT with the payload's claims plus `iat`, `exp` and a serial
/// number, issued `skew` seconds ahead of the device clock and valid for `lifetime`.
final class TestProvider {
    var lifetime: TimeInterval = 300
    var skew: TimeInterval = 0
    /// Thrown instead of returning a JWT while set.
    var failure: Error?
    /// Runs inside every call, before it returns or throws.
    var duringFetch: () -> Void = {}
    private let lock = NSLock()
    private var recorded: [String] = []
    var payloads: [String] { lock.lock(); defer { lock.unlock() }; return recorded }
    var calls: Int { payloads.count }

    func fetch(_ payload: String) throws -> String {
        lock.lock(); recorded.append(payload); let serial = recorded.count; lock.unlock()
        duringFetch()
        if let failure { throw failure }
        var claims = (try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]) ?? [:]
        let issued = (Date().timeIntervalSince1970 + skew).rounded(.down)
        claims["iat"] = issued
        claims["exp"] = issued + lifetime
        claims["n"] = serial
        return jws(claims)
    }
}

/// A data store with a WebView on it, so that WebKit's networking process is running and the cookie store answers.
@MainActor func liveStore() -> (WKWebsiteDataStore, WKWebView) {
    let store = WKWebsiteDataStore.nonPersistent()
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = store
    return (store, WKWebView(frame: .zero, configuration: configuration))
}

@MainActor func makePublisher(hosts: [String] = ["api.example.com"], binding: SessionBinding? = nil, provider: TestProvider = TestProvider(),
                              clock: TestClock? = TestClock(), store: WKWebsiteDataStore,
                              configure: (inout ApproovCookieConfiguration) -> Void = { _ in }) -> ApproovCookiePublisher {
    var configuration = ApproovCookieConfiguration(protectedHosts: hosts, binding: binding)
    configure(&configuration)
    let publisher = ApproovCookiePublisher(dataStore: store, configuration: configuration, provider: provider.fetch)
    if let clock { publisher.now = { clock.now } }
    return publisher
}

@MainActor func jwtCookies(in store: WKWebsiteDataStore) async -> [HTTPCookie] {
    await store.httpCookieStore.allCookies().filter { $0.name == "__Host-Approov-Token" }
}

@MainActor func jwtCookie(in store: WKWebsiteDataStore) async -> String? {
    await jwtCookies(in: store).first?.value
}

func sessionCookie(_ value: String, domain: String = "api.example.com", path: String = "/", expires: Date? = nil) -> HTTPCookie {
    var properties: [HTTPCookiePropertyKey: Any] = [.name: "sess", .value: value, .domain: domain, .path: path, .secure: "TRUE"]
    properties[.expires] = expires
    return HTTPCookie(properties: properties)!
}

extension ApproovCookiePublisher {
    func prepare(for url: URL?, headerBinding: String? = nil, hold: String? = nil) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            prepare(for: url, headerBinding: headerBinding, hold: hold) { c.resume(with: $0) }
        }
    }
}

let api = URL(string: "https://api.example.com/v1/orders")!

/// Returns after everything already queued on the main queue has run, such as `onStatusChange` calls.
func mainQueueDrained() async {
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { c.resume() } }
}
