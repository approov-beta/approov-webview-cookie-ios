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

import Foundation
import WebKit
import UIKit

/// The publisher's settings. The publisher copies and checks them when it is created.
public struct ApproovCookieConfiguration {
    public enum SameSite { case strict, lax, none }

    /// The hosts that get the cookie: `host` or `host:port`, such as `"api.example.com"`. Not URLs. HTTPS only.
    public var protectedHosts: [String]
    /// The session the JWT is bound to. Nil: an unbound JWT.
    public var binding: SessionBinding?
    public var cookieName = "__Host-Approov-Token"
    /// For every protected host. `.none` is for `file://` or custom-scheme pages that are not same-site with the API.
    public var sameSite: SameSite = .strict
    /// Used when the JWT's `exp` cannot be read (an encrypted JWT). Must not exceed the account's token lifetime.
    public var fallbackTokenLifetime: TimeInterval = 300
    /// Characters of the session value put in the `bind` claim. Never more than half of the value, never fewer than 8.
    public var bindingSuffixLength = 20
    /// Cookie binding: how often the session cookie is read when WebKit's cookie-store observer is silent for the data
    /// store (measured on non-persistent stores of iOS 18.6 and 26.2). At least 0.25 s. Unused while the observer works.
    public var sessionPollInterval: TimeInterval = 1
    /// Extra claims for the JWT payload, for example an audience. The publisher owns the `bind` claim.
    public var claims: [String: String] = [:]
    /// Receives a line for each failed attestation, for each renewal that failed while the current JWT was kept, and once
    /// if the cookie-store observer is silent. Requests in the wait after a failure attest nothing and log nothing.
    public var log: ((String) -> Void)?
    /// Called on the main thread after each attestation that leaves no valid JWT (with that attestation's SDK status, ARC
    /// and rejection reasons), and with `active` when a JWT is in the cookie again. Not called for requests in the wait
    /// after a failure (2 s to 30 s): they attest nothing. A device that keeps failing gets a call per attestation, so
    /// make what you do with `rejected` safe to repeat. See `ApproovCookieStatus`.
    public var onStatus: ((ApproovCookieStatus) -> Void)?

    public init(protectedHosts: [String], binding: SessionBinding? = nil) {
        self.protectedHosts = protectedHosts
        self.binding = binding
    }
}

public enum ApproovCookieError: Error, CustomStringConvertible {
    /// The Approov service could not be reached: no network, a poor network, the service unavailable, or a MITM
    /// detected on the way. A JWT that is still valid is kept.
    case transientFetch(String)
    /// The attestation was rejected and the SDK returned no JWT. The JWT and its cookies are deleted. `arc` and `reasons`
    /// are the SDK's Attestation Response Code and rejection reasons (empty unless enabled for the account).
    case attestationRejected(arc: String, reasons: String)
    /// Any other SDK status, such as `DISABLED` (Custom JWTs not enabled for the account) or `BAD_PAYLOAD`.
    case fetchFailed(String)
    /// No JWT could be published: none arrived, it was already expiring, the session kept changing, or `clear()` ran.
    case publication(String)

    public var description: String {
        switch self {
        case .transientFetch(let reason): return "Approov service not reachable: \(reason)"
        case .attestationRejected(let arc, let reasons):
            return "Approov attestation rejected" + (arc.isEmpty ? "" : ", ARC \(arc)") + (reasons.isEmpty ? "" : ", reasons \(reasons)")
        case .fetchFailed(let status): return "Approov Custom JWT fetch failed: \(status)"
        case .publication(let message): return message
        }
    }
}

/// What an attestation achieved, as `ApproovCookieConfiguration.onStatus` reports it.
///
/// A Custom JWT is not like an Approov token: when attestation fails, the SDK returns no JWT at all. Requests then go
/// out without the cookie and the backend rejects them. Use `rejected` to show your own page, natively or in the page
/// (see "When attestation fails" in docs/how-it-works.md). The publisher keeps trying, 2 s to 30 s apart, and reports
/// `active` when an attestation passes again.
public struct ApproovCookieStatus: Equatable {
    public enum Kind: String {
        /// A valid Custom JWT is in the cookie.
        case active
        /// The Approov service could not be reached (no network, a poor network, the service unavailable, a MITM
        /// detected) and there is no valid JWT left.
        case unavailable
        /// Attestation failed. See `arc` and `rejectionReasons`.
        case rejected
        /// Any other failure, usually in the integration: Custom JWTs not enabled for the account, a bad payload, or a
        /// device clock far ahead of the issuer.
        case failed
    }

    public let kind: Kind
    /// The SDK's status for the attestation, such as `REJECTED`, `NO_NETWORK` or `DISABLED`. Empty for `active` and for
    /// failures that did not come from the SDK.
    public let sdkStatus: String
    /// `rejected`: the attestation's Attestation Response Code. Every attestation has a new one. Empty unless enabled
    /// for the account. Log it for support. Do not show it to the user.
    public let arc: String
    /// `rejected`: the SDK's comma-separated rejection reasons, empty unless enabled for the account. Same advice.
    public let rejectionReasons: String
    /// What went wrong, for your log. Empty for `active`.
    public let detail: String

    public init(kind: Kind, sdkStatus: String = "", arc: String = "", rejectionReasons: String = "", detail: String = "") {
        self.kind = kind; self.sdkStatus = sdkStatus; self.arc = arc; self.rejectionReasons = rejectionReasons; self.detail = detail
    }

    /// `active`, `unavailable`, `rejected` or `failed`.
    public var name: String { kind.rawValue }

    /// JavaScript that tells a page this status: it sets `window.approovStatus` to `name` and fires an `approov:status`
    /// event with `detail.status`. The publisher never runs it. If your page should know, run it with
    /// `evaluateJavaScript` when you get a status and when a page finishes loading. It carries no ARC or reasons.
    public var pageScript: String {
        "window.approovStatus='\(name)';window.dispatchEvent(new CustomEvent('approov:status',{detail:{status:'\(name)'}}));"
    }
}

/// Keeps an Approov Custom JWT in a WKWebView cookie store, so that the WebView sends it with every request to the
/// protected hosts. Create one per data store with `ApproovWebViewCookie.publisher`.
///
/// WKWebView gives the app no call before each request, so the publisher prepares the cookie at these moments:
/// - before each `fetch` and asynchronous `XMLHttpRequest` to a protected host, through a small script it adds to the
///   pages of attached WebViews (see PageHook.swift);
/// - before each navigation to a protected host, through `ApproovCookieNavigationDelegate` or `decidePolicy`;
/// - when the JWT is due for renewal, on a timer, so that the requests the script does not see (images, scripts,
///   forms, frames) always find a valid JWT;
/// - with cookie binding, when the session cookie changes;
/// - when the app comes back to the foreground.
///
/// There is one JWT for all protected hosts, written to each host as a host-only cookie. A new one is fetched when there
/// is none, when less than a quarter of its lifetime is left (at least 2 s, at most 30 s), and when the session it is
/// bound to changes. Every fetch is an attestation.
public final class ApproovCookiePublisher: NSObject {

    /// The claim that carries the session binding.
    public static let bindingClaim = "bind"
    /// The shortest `bind` claim the publisher issues. The WAF rules reject a shorter one.
    static let minimumBindingLength = 8

    let configuration: ApproovCookieConfiguration
    let dataStore: WKWebsiteDataStore
    /// Returns a Custom JWT for a JSON payload. Every call is an attestation: the SDK does not cache Custom JWTs.
    private let provider: (String) throws -> String
    /// Lower-case hostnames that get the cookie: cookies are not port-scoped.
    let cookieHosts: [String]
    /// Preparations run here, one at a time. It is the only queue that changes a `JWT`.
    private let work = DispatchQueue(label: "io.approov.webviewcookie", qos: .userInitiated)
    private let lock = NSLock()

    /// Seconds that never jump and keep counting while the device sleeps. Tests replace it.
    var now: () -> TimeInterval = { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000 }

    // Guarded by `lock`.
    private var current: JWT?               // the JWT in the cookies, or the failed fetch for a binding
    private var generation = 0              // bumped by clear(): an older preparation must not publish
    private var waiting: [Waiter] = []      // asked for while a preparation runs
    private var preparing = false
    private var lastTarget: URL?            // the last request prepared: preparations without a URL bind for it
    private var observerUntested = false    // cookie binding: write once after observing begins, to test the observer
    private var reportedStatus: String?     // the key of the last status reported, see report(_:attested:)
    private var counters = (prepares: 0, providerCalls: 0, cookieWrites: 0, observerEvents: 0, sessionPolls: 0)

    // Main thread only.
    let views = NSHashTable<WKWebView>.weakObjects()
    let controllers = NSHashTable<WKUserContentController>.weakObjects()
    private var renewalTimer: Timer?
    private var pollTimer: Timer?
    private var observing = false
    private var observerCheckPending = false
    /// Tests set this to make the publisher behave as on a store whose cookie observer never fires.
    var ignoreObserverForTesting = false

    /// Counters for the unit tests and the harness.
    @_spi(ApproovInternal) public var stats: (prepares: Int, providerCalls: Int, cookieWrites: Int, observerEvents: Int, sessionPolls: Int) {
        locked { counters }
    }

    /// The JWT for one binding, and the state of fetching it.
    private final class JWT {
        let binding: String?                        // the bind claim, or nil for an unbound JWT
        var token: String?
        var expiry: TimeInterval = 0, renewAt: TimeInterval = 0
        var retryAt: TimeInterval = 0, retryDelay: TimeInterval = 0   // after a failed fetch: no new one before retryAt
        var failure: Error?
        init(binding: String?) { self.binding = binding }
    }

    private struct Waiter {
        let url: URL?
        let headerBinding: String?
        let hold: String?
        let completion: (Result<Void, Error>) -> Void
    }

    /// Header binding: requests prepared for a header value whose response has not arrived yet, by hold ID. Guarded by
    /// `holdsChanged`.
    private var holds: [String: (binding: String, granted: TimeInterval)] = [:]
    private let holdsChanged = NSCondition()
    /// The longest a new header value waits for the requests of the previous one.
    static let holdLimit: TimeInterval = 5

    /// `ApproovWebViewCookie.publisher` creates publishers with the Approov SDK as `provider`.
    @_spi(ApproovInternal) public init(dataStore: WKWebsiteDataStore, configuration: ApproovCookieConfiguration,
                                       provider: @escaping (String) throws -> String) {
        if let problem = Self.problem(in: configuration) { preconditionFailure(problem) }
        self.dataStore = dataStore
        self.configuration = configuration
        self.provider = provider
        self.cookieHosts = Array(NSOrderedSet(array: configuration.protectedHosts.map { Self.hostOnly($0).lowercased() })) as? [String] ?? []
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    /// What makes a configuration unusable, or nil. A publisher cannot be created with such a configuration.
    static func problem(in configuration: ApproovCookieConfiguration) -> String? {
        if configuration.protectedHosts.isEmpty { return "No protected hosts" }
        for host in configuration.protectedHosts where !matches(host, #"^[A-Za-z0-9.-]+(:[0-9]{1,5})?$"#) {
            return "Not a host or host:port: \(host)"
        }
        if !matches(configuration.cookieName, tokenPattern) { return "Invalid cookie name: \(configuration.cookieName)" }
        if !(configuration.fallbackTokenLifetime > 0) { return "fallbackTokenLifetime must be positive" }
        guard let binding = configuration.binding else { return nil }
        if !matches(binding.name, tokenPattern) { return "Invalid cookie or header name: \(binding.name)" }
        if binding.isHeader && binding.pageOrigins.isEmpty { return "Header binding needs the page origins" }
        for origin in binding.pageOrigins where !matches(origin, #"^https://[a-z0-9.-]+(:[0-9]{1,5})?$"#) {
            return "Not an HTTPS page origin such as https://shop.example.com: \(origin)"
        }
        return nil
    }

    private static let tokenPattern = #"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$"#
    private static func matches(_ value: String, _ pattern: String) -> Bool { value.range(of: pattern, options: .regularExpression) != nil }

    // MARK: public API

    /// Adds the request script to `webView`'s pages and starts the renewal timer. Call before loading content. The
    /// WebView must use the publisher's data store.
    @MainActor public func attach(to webView: WKWebView) {
        precondition(webView.configuration.websiteDataStore === dataStore, "The WebView must use the publisher's data store")
        views.add(webView)
        installHook(in: webView.configuration.userContentController)
        if configuration.binding?.isHeader == false && !observing {
            observing = true
            locked { observerUntested = true }
            dataStore.httpCookieStore.add(self)
        }
        prepare(for: nil) { _ in }
    }

    /// Stops the timers for `webView`. With no attached WebView left, the renewal timer and the cookie observer stop.
    /// A WebView released without this call is noticed when the next timer fires.
    @MainActor public func detach(from webView: WKWebView) {
        views.remove(webView)
        stopIfNoViewIsLeft()
    }

    /// Makes sure the cookie holds a valid JWT, bound to the current session. Optional: await it once before the first
    /// `load`, so that requests the script does not see (images, scripts) carry the cookie from the start. Call it after
    /// `attach(to:)`: until a WebView uses the data store, WebKit's cookie store can take tens of seconds to answer.
    public func prepare() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in prepare(for: nil) { c.resume(with: $0) } }
    }

    /// Forgets the JWT and deletes its cookies, for a logout or an account switch. A preparation that is running is
    /// discarded. With session binding this is not needed: the publisher follows the session.
    @MainActor public func clear() async {
        locked { generation += 1; current = nil; reportedStatus = nil }
        let store = dataStore.httpCookieStore
        for cookie in await store.allCookies() where isJWTCookie(cookie) { await store.deleteCookie(cookie) }
    }

    // MARK: preparation

    /// Queues a preparation for a request to `url` (nil: no particular request). Preparations run one at a time.
    /// Callers that arrive while one runs share the next one, because the session cookie may have changed after the
    /// running one read it. With header binding, callers with different header values get a preparation each, in the
    /// order they asked.
    /// `hold`: header binding, an ID for the request. When the preparation succeeds, the publisher holds the binding for
    /// it until `releaseHold` (see `waitForHolds`).
    func prepare(for url: URL?, headerBinding: String? = nil, hold: String? = nil, completion: @escaping (Result<Void, Error>) -> Void) {
        let start: Bool = locked {
            counters.prepares += 1
            if let url { lastTarget = url }
            waiting.append(Waiter(url: url, headerBinding: headerBinding, hold: hold, completion: completion))
            defer { preparing = true }
            return !preparing
        }
        if start { work.async { self.drain() } }
    }

    private func drain() {
        while true {
            let batch: [Waiter] = locked {
                defer { waiting = [] }
                if waiting.isEmpty { preparing = false }
                return waiting
            }
            if batch.isEmpty { return }
            var groups: [(headerBinding: String?, url: URL?, waiters: [Waiter])] = []
            for waiter in batch {
                if let i = groups.firstIndex(where: { $0.headerBinding == waiter.headerBinding }) {
                    groups[i].url = waiter.url ?? groups[i].url
                    groups[i].waiters.append(waiter)
                } else {
                    groups.append((waiter.headerBinding, waiter.url, [waiter]))
                }
            }
            for group in groups {
                let calls = locked { counters.providerCalls }
                let result = Result { try prepareNow(for: group.url, headerBinding: group.headerBinding) }
                report(result, attested: locked { counters.providerCalls } != calls)
                scheduleRenewal()
                if case .success = result, let binding = group.headerBinding {
                    // Granted before the next group runs, so that a preparation for another value waits for these.
                    holdsChanged.lock()
                    for hold in group.waiters.compactMap(\.hold) { holds[hold] = (binding, now()) }
                    holdsChanged.unlock()
                }
                group.waiters.forEach { $0.completion(result) }
            }
        }
    }

    private func prepareNow(for url: URL?, headerBinding requested: String?) throws {
        let (gen, remembered) = locked { (generation, lastTarget) }
        let target = url ?? remembered ?? URL(string: "https://\(configuration.protectedHosts[0])/")!
        let sessionCookie = configuration.binding.flatMap { $0.isHeader ? nil : $0.name }
        let sessionBinding = { (cookies: [HTTPCookie]) in
            sessionCookie.flatMap { Self.sessionBinding(in: cookies, named: $0, for: target, suffixLength: self.configuration.bindingSuffixLength) }
        }
        // Cookie binding: the session cookie can change while the attestation runs or the cookie is written, for
        // example when a login response arrives. A JWT bound to the old session would be rejected, so prepare again
        // for the new one. After three changes in a row, give up and leave no cookie rather than a wrong one. Nothing
        // else can change during a preparation, so the first pass returns.
        for _ in 0..<3 {
            var cookies = try onMain { await self.dataStore.httpCookieStore.allCookies() }
            let binding: String?
            if sessionCookie != nil {
                binding = sessionBinding(cookies)
            } else if configuration.binding != nil {
                // Header binding: a request without the header (a navigation, an image, the timer) keeps the current
                // JWT, whatever it is bound to. Only a request with another header value changes the binding.
                binding = requested ?? locked { current?.binding }
                if let binding { waitForHolds(except: binding) }
            } else {
                binding = nil
            }
            let jwt = try self.jwt(for: binding, generation: gen)
            if jwt.fetched && sessionCookie != nil {
                cookies = try onMain { await self.dataStore.httpCookieStore.allCookies() }
                if sessionBinding(cookies) != binding { continue }
            }
            let rewrite = jwt.fetched || locked { observerUntested }
            let hosts = rewrite ? cookieHosts : cookieHosts.filter { host in
                !cookies.contains { isJWTCookie($0) && $0.domain.lowercased() == host && $0.value == jwt.token }
            }
            if hosts.isEmpty { return }
            try write(jwt.token, expiry: jwt.expiry, to: hosts, generation: gen)
            if sessionCookie == nil { return }
            cookies = try onMain { await self.dataStore.httpCookieStore.allCookies() }
            if sessionBinding(cookies) == binding { return }
            try deleteCookies(generation: gen)
        }
        try deleteCookies(generation: gen)
        throw Self.sessionChurn
    }

    /// The JWT for `binding`, fetched when there is none or it is due for renewal.
    ///
    /// After a failed fetch the provider is not asked again for the same binding until the retry time (2 s, then
    /// doubling up to 30 s). Otherwise a device that fails attestation would attest again for every request. A
    /// temporary failure keeps a JWT that is still valid; any other failure deletes it and its cookies.
    private func jwt(for binding: String?, generation gen: Int) throws -> (token: String, expiry: TimeInterval, fetched: Bool) {
        let jwt: JWT = try locked {
            guard generation == gen else { throw Self.cleared }
            if let current, current.binding == binding { return current }
            current = JWT(binding: binding)
            return current!
        }
        var time = now()
        if let token = jwt.token, time < jwt.renewAt { return (token, jwt.expiry, false) }
        if time < jwt.retryAt {
            if let token = jwt.token, jwt.expiry > time + 1 { return (token, jwt.expiry, false) }
            throw jwt.failure ?? ApproovCookieError.transientFetch("the next Custom JWT fetch is delayed")
        }
        locked { counters.providerCalls += 1 }
        let started = now()
        do {
            let token = try provider(Self.customJWTPayload(claims: configuration.claims, binding: binding))
            time = now()
            let expiry = token.isEmpty ? 0 : localExpiry(of: token, fetchStarted: started)
            // Expired on arrival means the device clock is far ahead of the issuer. Fetching again gives the same.
            guard expiry > time + 1 else {
                throw ApproovCookieError.publication("the Custom JWT is missing or already expiring when it arrives: check the device clock")
            }
            jwt.token = token
            jwt.expiry = expiry
            jwt.renewAt = expiry - Self.refreshLead(lifetime: expiry - time)
            jwt.retryAt = 0
            jwt.retryDelay = 0
            jwt.failure = nil
            return (token, expiry, true)
        } catch {
            time = now()
            jwt.retryDelay = Self.retryDelay(after: jwt.retryDelay)
            jwt.retryAt = time + jwt.retryDelay
            jwt.failure = error
            if case ApproovCookieError.transientFetch = error, let token = jwt.token, jwt.expiry > time + 1 {
                configuration.log?("Custom JWT renewal failed, keeping the current one: \(error)")
                return (token, jwt.expiry, false)
            }
            jwt.token = nil
            jwt.expiry = 0
            jwt.renewAt = 0
            try deleteCookies(generation: gen)
            throw error
        }
    }

    /// Header binding: waits until no request prepared for another header value is still on its way, that is until each
    /// has had its response or was prepared more than `holdLimit` ago.
    ///
    /// Android's WebView adds the cookie as soon as `shouldInterceptRequest` returns. Here a prepared request leaves only
    /// after the page script has heard back, and a cross-origin one after its preflight. Switching the cookie to another
    /// value in that time would send the request with a JWT bound to the wrong value. The time limit covers pages that
    /// went away and long-running requests. Runs on `work`.
    private func waitForHolds(except binding: String) {
        holdsChanged.lock()
        defer { holdsChanged.unlock() }
        while holds.values.contains(where: { $0.binding != binding && now() - $0.granted < Self.holdLimit }) {
            holdsChanged.wait(until: Date().addingTimeInterval(0.25))
        }
        holds = holds.filter { now() - $0.value.granted < Self.holdLimit }
    }

    /// The page script reports that the request with this hold ID has had its response, failed or was dropped.
    func releaseHold(_ id: String) {
        holdsChanged.lock()
        holds[id] = nil
        holdsChanged.broadcast()
        holdsChanged.unlock()
    }

    /// When a JWT fetched at `started` expires, on the publisher's clock. A JWT is issued during the fetch, so with an
    /// `iat` claim it ends no earlier than `exp - iat` after the fetch began, however far the device's wall clock is from
    /// the issuer's. Without `iat`, `exp` is compared with the device's wall clock; without `exp`, the fallback applies.
    func localExpiry(of token: String, fetchStarted started: TimeInterval) -> TimeInterval {
        let claims = Self.claims(of: token)
        let exp = claims?["exp"] as? Double, iat = claims?["iat"] as? Double
        if let exp, let iat, iat < exp { return started + (exp - iat) }
        if let exp { return now() + exp - Date().timeIntervalSince1970 }
        return started + configuration.fallbackTokenLifetime
    }

    /// How long before `exp` a JWT is renewed: a quarter of its lifetime, at least 2 s and at most 30 s.
    static func refreshLead(lifetime: TimeInterval) -> TimeInterval { max(2, min(30, lifetime / 4)) }

    /// The wait after a failed fetch: 2 s, then doubling up to 30 s.
    static func retryDelay(after previous: TimeInterval) -> TimeInterval { min(30, max(2, previous * 2)) }

    static let cleared = ApproovCookieError.publication("the publisher was cleared")
    static let sessionChurn = ApproovCookieError.publication("the session cookie changed during three preparations in a row")

    /// Logs a failed attestation and calls `onStatus` with its result. A preparation that attested nothing (a request in
    /// the wait after a failure) reports only a status that is new, so a device that fails attestation gets one call and
    /// one log line per attestation, not per request. `active` is reported when the last status was something else.
    private func report(_ result: Result<Void, Error>, attested: Bool) {
        let status: ApproovCookieStatus
        switch result {
        case .success:
            status = ApproovCookieStatus(kind: .active)
        case .failure(let error):
            guard let failed = Self.status(for: error) else {
                configuration.log?("Preparation failed: \(error)")     // discarded by clear(), or the session kept changing
                return
            }
            status = failed
        }
        let key = Self.key(of: status)
        let report: Bool = locked {
            defer { reportedStatus = key }
            return reportedStatus != key || (attested && status.kind != .active)
        }
        guard report else { return }
        if case .failure(let error) = result { configuration.log?("Preparation failed: \(error)") }
        if let onStatus = configuration.onStatus { DispatchQueue.main.async { onStatus(status) } }
    }

    /// The status a failed preparation reports, or nil when it does not change the status.
    static func status(for error: Error) -> ApproovCookieStatus? {
        switch error {
        case ApproovCookieError.attestationRejected(let arc, let reasons):
            return ApproovCookieStatus(kind: .rejected, sdkStatus: "REJECTED", arc: arc, rejectionReasons: reasons, detail: String(describing: error))
        case ApproovCookieError.transientFetch(let reason):
            return ApproovCookieStatus(kind: .unavailable, sdkStatus: reason, detail: String(describing: error))
        case ApproovCookieError.fetchFailed(let sdkStatus):
            return ApproovCookieStatus(kind: .failed, sdkStatus: sdkStatus, detail: String(describing: error))
        case ApproovCookieError.publication(let message) where message == cleared.description || message == sessionChurn.description:
            return nil
        default:
            return ApproovCookieStatus(kind: .failed, detail: String(describing: error))
        }
    }

    /// Statuses with the same key are the same for the app when nothing was attested: an unavailable service whatever
    /// the network reason, a rejection whatever its ARC.
    static func key(of status: ApproovCookieStatus) -> String {
        status.kind == .failed ? "failed \(status.sdkStatus) \(status.detail)" : status.kind.rawValue
    }

    // MARK: cookies

    func isJWTCookie(_ cookie: HTTPCookie) -> Bool {
        cookie.name == configuration.cookieName && cookieHosts.contains(cookie.domain.lowercased())
    }

    private func write(_ token: String, expiry: TimeInterval, to hosts: [String], generation gen: Int) throws {
        let written = try onMain { () -> Bool in
            let store = self.dataStore.httpCookieStore
            let eventsBefore = self.locked { self.counters.observerEvents }
            for host in hosts {
                guard let cookie = self.makeCookie(host: host, token: token, lifetime: expiry - self.now()) else {
                    throw ApproovCookieError.publication("cannot build the cookie for \(host)")
                }
                await store.setCookie(cookie)
                // clear() can run during any of these waits. What this preparation wrote is then taken out again.
                guard self.locked({ self.generation == gen }) else {
                    for stale in await store.allCookies() where self.isJWTCookie(stale) && stale.value == token { await store.deleteCookie(stale) }
                    return false
                }
            }
            self.locked { self.counters.cookieWrites += 1; self.observerUntested = false }
            self.checkObserver(eventsBeforeWrite: eventsBefore)
            return true
        }
        guard written else { throw Self.cleared }
    }

    /// Deletes the JWT cookies, unless clear() ran since the preparation began: it deleted them already.
    private func deleteCookies(generation gen: Int) throws {
        try onMain {
            guard self.locked({ self.generation == gen }) else { throw Self.cleared }
            let store = self.dataStore.httpCookieStore
            for cookie in await store.allCookies() where self.isJWTCookie(cookie) { await store.deleteCookie(cookie) }
        }
    }

    /// The cookie: host-only, Secure, HttpOnly, Path=/, and Max-Age and Expires at the end of `lifetime`. Rounded down:
    /// the cookie may end up to a second before the JWT, never after it.
    func makeCookie(host: String, token: String, lifetime: TimeInterval) -> HTTPCookie? {
        let maxAge = max(0, Int(lifetime.rounded(.down)))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let sameSite: String
        switch configuration.sameSite { case .strict: sameSite = "Strict"; case .lax: sameSite = "Lax"; case .none: sameSite = "None" }
        let expires = formatter.string(from: Date().addingTimeInterval(TimeInterval(maxAge)))
        let header = "\(configuration.cookieName)=\(token); Secure; HttpOnly; Path=/; SameSite=\(sameSite); Max-Age=\(maxAge); Expires=\(expires)"
        guard let url = URL(string: "https://\(host)/") else { return nil }
        return HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url).first
    }

    // MARK: timers

    /// After a preparation: wake up when the JWT is due for renewal, or when the wait after a failed fetch ends.
    /// Runs on `work`, the only queue that changes a JWT.
    private func scheduleRenewal() {
        let wake: TimeInterval? = locked {
            guard let jwt = current else { return nil }
            if jwt.token != nil { return max(jwt.renewAt, jwt.retryAt) }
            return jwt.retryAt > 0 ? jwt.retryAt : nil
        }
        let delay = wake.map { max(0.05, $0 - now() + 0.05) }
        Task { @MainActor [weak self] in self?.setRenewalTimer(after: delay) }
    }

    /// Only while a WebView is attached: without one nothing sends the cookie, and a renewal costs an attestation.
    @MainActor private func setRenewalTimer(after delay: TimeInterval?) {
        renewalTimer?.invalidate()
        renewalTimer = nil
        guard let delay, !views.allObjects.isEmpty else { return }
        renewalTimer = timer(after: delay) { [weak self] in self?.timerFired() }
    }

    /// A timer on the main run loop that also fires while the user scrolls (a default-mode timer does not).
    private func timer(after interval: TimeInterval, repeats: Bool = false, _ fire: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats) { _ in Task { @MainActor in fire() } }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    /// A timer fired: prepare, unless every attached WebView is gone, in which case the timers stop.
    @MainActor private func timerFired() {
        if stopIfNoViewIsLeft() { return }
        prepare(for: nil) { _ in }
    }

    @MainActor @discardableResult private func stopIfNoViewIsLeft() -> Bool {
        guard views.allObjects.isEmpty else { return false }        // a weak table's count can include released objects
        renewalTimer?.invalidate(); renewalTimer = nil
        pollTimer?.invalidate(); pollTimer = nil
        if observing { observing = false; dataStore.httpCookieStore.remove(self) }
        return true
    }

    /// Back in the foreground: timers do not run while the app is suspended, so the JWT may be due.
    @objc private func appDidBecomeActive() {
        Task { @MainActor [weak self] in
            guard let self, !self.stopIfNoViewIsLeft() else { return }
            self.prepare(for: nil) { _ in }
        }
    }

    /// Cookie binding follows the session cookie for the requests the script does not hold. Every cookie write of the
    /// publisher changes the store, so it must come back as an observer event. When none has arrived a second after a
    /// write, the observer is silent for this store, and the session cookie is read on a timer until an event arrives.
    /// `before` is the event count taken before the write: the event can arrive while the write is still awaited.
    @MainActor private func checkObserver(eventsBeforeWrite before: Int) {
        guard observing, pollTimer == nil, !observerCheckPending else { return }
        observerCheckPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.observerCheckPending = false
            guard self.observing, self.pollTimer == nil, self.locked({ self.counters.observerEvents }) == before else { return }
            let interval = max(0.25, self.configuration.sessionPollInterval)
            self.configuration.log?("The cookie-store observer is silent for this data store: reading the session cookie every \(interval) s instead")
            self.pollTimer = self.timer(after: interval, repeats: true) { [weak self] in
                guard let self, !self.stopIfNoViewIsLeft() else { return }
                self.locked { self.counters.sessionPolls += 1 }
                self.prepare(for: nil) { _ in }
            }
        }
    }

    // MARK: helpers

    /// Runs main-actor work from the preparation queue and waits for it.
    private func onMain<T>(_ body: @escaping @MainActor () async throws -> T) throws -> T {
        let semaphore = DispatchSemaphore(value: 0)
        var outcome: Result<T, Error>?
        DispatchQueue.main.async {
            Task { @MainActor in
                do { outcome = .success(try await body()) } catch { outcome = .failure(error) }
                semaphore.signal()
            }
        }
        semaphore.wait()
        return try outcome!.get()
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }

    /// True for an HTTPS URL to a protected host: an entry `host` matches any port, `host:port` only that port.
    func isProtected(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, let host = url.host?.lowercased() else { return false }
        return configuration.protectedHosts.contains { entry in
            let entry = entry.lowercased()
            if let port = Self.port(of: entry) { return Self.hostOnly(entry) == host && (url.port ?? 443) == port }
            return entry == host
        }
    }

    static func hostOnly(_ entry: String) -> String { entry.split(separator: ":").first.map(String.init) ?? entry }
    static func port(of entry: String) -> Int? { let parts = entry.split(separator: ":"); return parts.count == 2 ? Int(parts[1]) : nil }

    /// A request URL as the page script reports it. A browser leaves characters such as `|` unescaped in a query, and
    /// before iOS 17 `URL(string:)` returns nil for those, so such a string is parsed again with them percent-encoded.
    /// That changes neither the host nor the path the publisher looks at.
    static func requestURL(_ string: String, parse: (String) -> URL? = { URL(string: $0) }) -> URL? {
        if let url = parse(string) { return url }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.insert(charactersIn: "#%")
        return string.addingPercentEncoding(withAllowedCharacters: allowed).flatMap(parse)
    }

    // MARK: session binding and the JWT payload

    /// Cookie binding for a request to `url`: a suffix of the value of the cookie `name` that the browser would send
    /// there. Nil when there is no such cookie, or more than one, or its value is too short to bind to.
    static func sessionBinding(in cookies: [HTTPCookie], named name: String, for url: URL, suffixLength: Int) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        // As sent, with a trailing slash and escapes kept: URL.path drops both, and a cookie with Path=/app/ would not
        // match a request to /app/.
        let sentPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path
        let path = sentPath.isEmpty ? "/" : sentPath
        let sent = cookies.filter { cookie in
            guard cookie.name == name, cookie.expiresDate.map({ $0 > Date() }) ?? true else { return false }
            let domain = cookie.domain.lowercased()
            let domainMatches = domain.hasPrefix(".") ? (host == domain.dropFirst() || host.hasSuffix(domain)) : host == domain
            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            let pathMatches = path == cookiePath || (path.hasPrefix(cookiePath) && (cookiePath.hasSuffix("/") || path.dropFirst(cookiePath.count).hasPrefix("/")))
            return domainMatches && pathMatches
        }
        // Two session cookies: the backend rejects the request whatever the JWT is bound to.
        return sent.count == 1 ? bindingSuffix(of: sent[0].value, length: suffixLength) : nil
    }

    /// The last `length` characters of a session value, but never more than half of it and never fewer than 8. Nil for
    /// a value too short to give that many.
    static func bindingSuffix(of value: String, length: Int) -> String? {
        let count = min(max(length, minimumBindingLength), value.count / 2)
        return count >= minimumBindingLength ? String(value.suffix(count)) : nil
    }

    /// Header binding: what the page script may send as the suffix of a header value. It applies the same rule as
    /// `bindingSuffix`, so the suffix has 8 to `suffixLength` printable ASCII characters and no comma.
    static func isHeaderBinding(_ value: String, suffixLength: Int) -> Bool {
        (minimumBindingLength...max(minimumBindingLength, suffixLength)).contains(value.count)
            && value.unicodeScalars.allSatisfy { (0x20...0x7e).contains($0.value) && $0 != "," }
    }

    /// The JSON payload of the Custom JWT: the configured claims, and the binding claim when there is one.
    static func customJWTPayload(claims: [String: String], binding: String?) -> String {
        var payload = claims
        payload[bindingClaim] = binding
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    /// The claims of a JWS, unverified: they only tell the publisher when to renew. Nil for an encrypted or unreadable JWT.
    static func claims(of token: String) -> [String: Any]? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

extension ApproovCookiePublisher: WKHTTPCookieStoreObserver {
    /// Cookie binding: a response may have set, changed or removed the session cookie. Prepare again, so that requests
    /// the script does not hold (images, scripts) soon carry a JWT for the new session. With nothing changed this reads
    /// the store and writes nothing, so the publisher's own cookie write does not start a loop.
    public func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        if ignoreObserverForTesting { return }
        locked { counters.observerEvents += 1 }
        if pollTimer != nil { pollTimer?.invalidate(); pollTimer = nil }    // the observer works after all
        prepare(for: nil) { _ in }
    }
}
