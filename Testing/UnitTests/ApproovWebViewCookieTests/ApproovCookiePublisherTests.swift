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

final class ApproovCookiePublisherTests: XCTestCase {

    // MARK: configuration and helpers

    func testConfigurationsThatCannotWorkAreRefused() {
        func problem(_ hosts: [String] = ["api.example.com"], _ change: (inout ApproovCookieConfiguration) -> Void = { _ in }) -> String? {
            var configuration = ApproovCookieConfiguration(protectedHosts: hosts)
            change(&configuration)
            return ApproovCookiePublisher.problem(in: configuration)
        }
        XCTAssertNil(problem())
        XCTAssertNil(problem(["api.example.com", "api.example.com:8443", "API.Example.com"]))
        XCTAssertNotNil(problem([]))
        XCTAssertNotNil(problem(["https://api.example.com/"]), "a URL instead of a host")
        XCTAssertNotNil(problem(["api.example.com/v1"]))
        XCTAssertNotNil(problem { $0.cookieName = "bad name" })
        XCTAssertNotNil(problem { $0.fallbackTokenLifetime = 0 })
        XCTAssertNil(problem { $0.binding = .cookie("sess") })
        XCTAssertNotNil(problem { $0.binding = .cookie("sess;x") })
        XCTAssertNil(problem { $0.binding = .header("Authorization", pageOrigins: ["https://shop.example.com"]) })
        XCTAssertNotNil(problem { $0.binding = .header("Authorization", pageOrigins: []) }, "header binding needs the page origins")
        XCTAssertNotNil(problem { $0.binding = .header("Authorization", pageOrigins: ["http://shop.example.com"]) },
                        "a page served over HTTP can be changed on the way")
        XCTAssertNotNil(problem { $0.binding = .header("Authorization", pageOrigins: ["https://shop.example.com/"]) }, "an origin, not a URL")
        XCTAssertNotNil(problem { $0.binding = .header("Bad Header", pageOrigins: ["https://shop.example.com"]) })
    }

    func testPageOriginsAreSpelledAsLocationOriginSpellsThem() {
        let binding = SessionBinding.header("Authorization", pageOrigins: ["https://Shop.Example.com:443", "https://shop.example.com:8443"])
        XCTAssertEqual(binding.pageOrigins, ["https://shop.example.com", "https://shop.example.com:8443"])
        XCTAssertEqual(binding.name, "authorization")
    }

    @MainActor func testProtectedURLMatching() {
        let (store, _) = liveStore()
        let p = makePublisher(hosts: ["api.example.com", "pay.example.com:8443", "web.example.com:443"], store: store)
        XCTAssertTrue(p.isProtected(URL(string: "https://api.example.com/v1/x")!))
        XCTAssertTrue(p.isProtected(URL(string: "https://API.example.com:9000/v1/x")!), "a host entry without a port matches any port")
        XCTAssertTrue(p.isProtected(URL(string: "https://pay.example.com:8443/")!))
        XCTAssertFalse(p.isProtected(URL(string: "https://pay.example.com/")!))
        XCTAssertTrue(p.isProtected(URL(string: "https://web.example.com/")!), "host:443 matches a URL without a port")
        XCTAssertFalse(p.isProtected(URL(string: "http://api.example.com/")!))
        XCTAssertFalse(p.isProtected(URL(string: "https://evil.example.com/")!))
        XCTAssertFalse(p.isProtected(URL(string: "https://user:pass@api.example.com/")!))
        XCTAssertEqual(p.cookieHosts, ["api.example.com", "pay.example.com", "web.example.com"])
    }

    @available(iOS 17.0, *)
    func testRequestURLWithCharactersBrowsersLeaveUnescapedIsStillParsed() throws {
        // What URL(string:) did before iOS 17: nil for characters outside the URL grammar.
        let strict: (String) -> URL? = { URL(string: $0, encodingInvalidCharacters: false) }
        let raw = "https://api.example.com:8443/v1/search?q=a|b&filter={x}&p=%20y#top"
        XCTAssertNil(strict(raw), "the case this guards against")
        let url = try XCTUnwrap(ApproovCookiePublisher.requestURL(raw, parse: strict))
        XCTAssertEqual(url.host, "api.example.com")
        XCTAssertEqual(url.port, 8443)
        XCTAssertEqual(url.path, "/v1/search")
        XCTAssertNil(ApproovCookiePublisher.requestURL("", parse: strict))
    }

    @MainActor func testCookieAttributes() throws {
        let (store, _) = liveStore()
        let cookie = try XCTUnwrap(makePublisher(store: store).makeCookie(host: "api.example.com", token: "tok.en.x", lifetime: 120.9))
        XCTAssertEqual(cookie.name, "__Host-Approov-Token")
        XCTAssertEqual(cookie.value, "tok.en.x")
        XCTAssertEqual(cookie.domain, "api.example.com")
        XCTAssertEqual(cookie.path, "/")
        XCTAssertTrue(cookie.isSecure)
        XCTAssertTrue(cookie.isHTTPOnly)
        XCTAssertEqual(cookie.sameSitePolicy, .sameSiteStrict)
        // Rounded down: the cookie never outlives the JWT, and ends at most two seconds before it.
        let left = try XCTUnwrap(cookie.expiresDate).timeIntervalSinceNow
        XCTAssertLessThanOrEqual(left, 120.9)
        XCTAssertGreaterThan(left, 118.9)
        let lax = makePublisher(store: store) { $0.sameSite = .lax }.makeCookie(host: "a.example.com", token: "t", lifetime: 60)
        XCTAssertEqual(lax?.sameSitePolicy, .sameSiteLax)
        let none = try XCTUnwrap(makePublisher(store: store) { $0.sameSite = .none }.makeCookie(host: "a.example.com", token: "t", lifetime: 60))
        XCTAssertNotEqual(none.sameSitePolicy, .sameSiteStrict)
        XCTAssertNotEqual(none.sameSitePolicy, .sameSiteLax)
    }

    func testBindingSuffixNeverExceedsHalfTheValueAndIsNeverShorterThanEight() {
        XCTAssertEqual(ApproovCookiePublisher.bindingSuffix(of: String(repeating: "a", count: 30) + "0123456789abcdefghij", length: 20), "0123456789abcdefghij")
        XCTAssertEqual(ApproovCookiePublisher.bindingSuffix(of: "0123456789abcdefghijklmn", length: 20), "cdefghijklmn", "24 characters: half")
        XCTAssertEqual(ApproovCookiePublisher.bindingSuffix(of: "01234567abcdefgh", length: 20), "abcdefgh", "16 is the shortest value that binds")
        XCTAssertEqual(ApproovCookiePublisher.bindingSuffix(of: "01234567abcdefghi", length: 20), "bcdefghi", "17: the floor of half")
        XCTAssertNil(ApproovCookiePublisher.bindingSuffix(of: "0123456abcdefgh", length: 20), "15 characters would give 7")
        XCTAssertNil(ApproovCookiePublisher.bindingSuffix(of: "", length: 20))
        let long = String(repeating: "a", count: 30) + "0123456789abcdefghij"
        XCTAssertEqual(ApproovCookiePublisher.bindingSuffix(of: long, length: 4), "cdefghij", "a configured length under 8 is raised to 8")
    }

    func testSessionBindingReadsTheOneCookieTheBrowserWouldSend() {
        let url = URL(string: "https://api.example.com/v1/cart")!
        func binding(_ cookies: [HTTPCookie]) -> String? { ApproovCookiePublisher.sessionBinding(in: cookies, named: "sess", for: url, suffixLength: 4) }
        XCTAssertEqual(binding([sessionCookie("rootrootrootrootrootROOT")]), "rootROOT")
        XCTAssertEqual(binding([sessionCookie("deepdeepdeepdeepdeepDEEP", path: "/v1")]), "deepDEEP")
        XCTAssertEqual(binding([sessionCookie("parentparentparentPARENT", domain: ".example.com")]), "ntPARENT", "a cookie of a parent domain")
        XCTAssertNil(binding([sessionCookie("rootrootrootrootrootROOT"), sessionCookie("deepdeepdeepdeepdeepDEEP", path: "/v1")]),
                     "two session cookies go out together, and the backend rejects that whatever the binding")
        XCTAssertNil(binding([sessionCookie("otherotherotherotherOTHER", domain: "other.example.com")]))
        XCTAssertNil(binding([sessionCookie("wrongwrongwrongwrongWRONG", path: "/v10")]))
        XCTAssertNil(binding([sessionCookie("expiredexpiredexpiredEXPIRED", expires: Date(timeIntervalSinceNow: -60))]))
        XCTAssertNil(binding([sessionCookie("tooshort")]))
        XCTAssertNil(binding([]))
        // The path as sent: a trailing slash counts.
        let app = URL(string: "https://api.example.com/myapp/")!
        XCTAssertEqual(ApproovCookiePublisher.sessionBinding(in: [sessionCookie("slashslashslashslashSLASH", path: "/myapp/")], named: "sess",
                                                             for: app, suffixLength: 4), "ashSLASH")
    }

    func testHeaderBindingFromThePageIsChecked() {
        XCTAssertTrue(ApproovCookiePublisher.isHeaderBinding("abcdefgh", suffixLength: 20))
        XCTAssertTrue(ApproovCookiePublisher.isHeaderBinding("arer abc-def_01234/+=", suffixLength: 21))
        XCTAssertFalse(ApproovCookiePublisher.isHeaderBinding("abcdefg", suffixLength: 20), "under 8")
        XCTAssertFalse(ApproovCookiePublisher.isHeaderBinding(String(repeating: "a", count: 21), suffixLength: 20), "over the suffix length")
        XCTAssertFalse(ApproovCookiePublisher.isHeaderBinding("abcd, efgh", suffixLength: 20))
        XCTAssertFalse(ApproovCookiePublisher.isHeaderBinding("abcdefg\n", suffixLength: 20))
        XCTAssertFalse(ApproovCookiePublisher.isHeaderBinding("abcdefgé", suffixLength: 20))
    }

    func testCustomJWTPayload() {
        XCTAssertEqual(ApproovCookiePublisher.customJWTPayload(claims: [:], binding: nil), "{}")
        XCTAssertEqual(ApproovCookiePublisher.customJWTPayload(claims: ["aud": "webview", "bind": "configured"], binding: "a/b\"c"),
                       #"{"aud":"webview","bind":"a/b\"c"}"#, "the publisher owns bind, and slashes stay as they are")
        XCTAssertEqual(ApproovCookiePublisher.customJWTPayload(claims: ["bind": "configured"], binding: nil), "{}")
    }

    func testClaimsAreReadFromAJWSOnly() {
        XCTAssertEqual(ApproovCookiePublisher.claims(of: jws(["exp": 1700000000]))?["exp"] as? Double, 1700000000)
        XCTAssertNil(ApproovCookiePublisher.claims(of: "a.b.c.d.e"), "an encrypted JWT")
        XCTAssertNil(ApproovCookiePublisher.claims(of: "not a token"))
        XCTAssertNil(ApproovCookiePublisher.claims(of: "a..c"))
    }

    @MainActor func testLifetimeComesFromExpMinusIatThenExpThenTheFallback() {
        let (store, _) = liveStore()
        let clock = TestClock()
        let p = makePublisher(clock: clock, store: store) { $0.fallbackTokenLifetime = 120 }
        let wall = Date().timeIntervalSince1970
        XCTAssertEqual(p.localExpiry(of: jws(["iat": wall + 5000, "exp": wall + 5300]), fetchStarted: 900), 1200, "exp - iat from the fetch start")
        XCTAssertEqual(p.localExpiry(of: jws(["exp": wall + 60]), fetchStarted: 900), clock.now + 60, accuracy: 1, "exp on the device's wall clock")
        XCTAssertEqual(p.localExpiry(of: "encrypted.jwe.a.b.c", fetchStarted: 900), 1020, "the fallback")
    }

    func testRefreshLeadAndRetryDelay() {
        XCTAssertEqual(ApproovCookiePublisher.refreshLead(lifetime: 315), 30)
        XCTAssertEqual(ApproovCookiePublisher.refreshLead(lifetime: 45), 11.25)
        XCTAssertEqual(ApproovCookiePublisher.refreshLead(lifetime: 6), 2)
        var delays: [TimeInterval] = [], delay: TimeInterval = 0
        for _ in 0..<7 { delay = ApproovCookiePublisher.retryDelay(after: delay); delays.append(delay) }
        XCTAssertEqual(delays, [2, 4, 8, 16, 30, 30, 30])
    }

    // MARK: one JWT for all hosts

    @MainActor func testOneJWTServesEveryHostAndABurstSharesOneAttestation() async throws {
        let (store, _) = liveStore()
        let provider = TestProvider()
        provider.duringFetch = { Thread.sleep(forTimeInterval: 0.1) }
        let p = makePublisher(hosts: ["a.example.com", "b.example.com:8443", "c.example.com"], provider: provider, store: store)
        async let first: Void = p.prepare()
        async let second: Void = p.prepare(for: URL(string: "https://b.example.com:8443/x")!)
        async let third: Void = p.prepare(for: URL(string: "https://c.example.com/y")!)
        _ = try await (first, second, third)
        XCTAssertEqual(provider.calls, 1)
        let cookies = await jwtCookies(in: store)
        XCTAssertEqual(Set(cookies.map(\.domain)), ["a.example.com", "b.example.com", "c.example.com"])
        XCTAssertEqual(Set(cookies.map(\.value)).count, 1, "the same JWT on every host")
        let writes = p.stats.cookieWrites
        try await p.prepare(for: URL(string: "https://a.example.com/")!)
        XCTAssertEqual(p.stats.cookieWrites, writes, "a JWT already in the store is not written again")
        XCTAssertEqual(provider.calls, 1)
    }

    @MainActor func testACookieWipedByTheAppIsWrittenAgainWithoutAnAttestation() async throws {
        let (store, _) = liveStore()
        let provider = TestProvider()
        let p = makePublisher(hosts: ["a.example.com", "b.example.com"], provider: provider, store: store)
        try await p.prepare()
        let token = await jwtCookie(in: store)
        for cookie in await jwtCookies(in: store) where cookie.domain == "b.example.com" { await store.httpCookieStore.deleteCookie(cookie) }
        try await p.prepare(for: URL(string: "https://a.example.com/")!)
        let cookies = await jwtCookies(in: store)
        XCTAssertEqual(cookies.count, 2)
        XCTAssertTrue(cookies.allSatisfy { $0.value == token })
        XCTAssertEqual(provider.calls, 1)
    }

    // MARK: renewal and failures

    @MainActor func testRenewsAQuarterOfTheLifetimeBeforeExpiry() async throws {
        let (store, _) = liveStore()
        let (provider, clock) = (TestProvider(), TestClock())
        let p = makePublisher(provider: provider, clock: clock, store: store)    // 300 s: renewed 30 s before the end
        try await p.prepare()
        let first = await jwtCookie(in: store)
        clock.advance(260)
        try await p.prepare(for: api)
        XCTAssertEqual(provider.calls, 1, "40 s left: not due yet")
        clock.advance(15)
        try await p.prepare(for: api)
        XCTAssertEqual(provider.calls, 2, "25 s left: renewed while the old JWT is still valid")
        let second = await jwtCookie(in: store)
        XCTAssertNotEqual(second, first)
        try await p.prepare(for: api)
        XCTAssertEqual(provider.calls, 2)
    }

    /// Approov Custom JWTs carry `iat`, so their lifetime is known without trusting the device clock.
    @MainActor func testLifetimeIsTheSameWhateverTheDeviceClock() async throws {
        for skew in [-400.0, 400.0] {
            let (store, _) = liveStore()
            let (provider, clock) = (TestProvider(), TestClock())
            provider.skew = skew
            let p = makePublisher(provider: provider, clock: clock, store: store)
            let before = Date().timeIntervalSince1970
            try await p.prepare()
            let cookies = await jwtCookies(in: store)
            let expires = try XCTUnwrap(cookies.first?.expiresDate).timeIntervalSince1970
            XCTAssertGreaterThan(expires, before + 297, "skew \(skew)")
            XCTAssertLessThan(expires, before + 301 + 60, "skew \(skew)")    // the store can take long to answer
            clock.advance(260)
            try await p.prepare()
            XCTAssertEqual(provider.calls, 1, "skew \(skew): the JWT is kept for its real lifetime")
        }
    }

    @MainActor func testATemporaryFailureKeepsTheValidJWTAndBacksOff() async throws {
        var log: [String] = []
        let (store, _) = liveStore()
        let (provider, clock) = (TestProvider(), TestClock())
        let p = makePublisher(provider: provider, clock: clock, store: store) { $0.log = { log.append($0) } }
        try await p.prepare()
        let first = await jwtCookie(in: store)

        provider.failure = ApproovCookieError.transientFetch("no network")
        clock.advance(275)                      // due for renewal, 25 s left
        try await p.prepare(for: api)           // must not throw: the JWT in hand is still valid
        try await p.prepare(for: api)
        try await p.prepare()
        XCTAssertEqual(provider.calls, 2, "no attestation for every request right after a failure")
        let kept = await jwtCookie(in: store)
        XCTAssertEqual(kept, first)
        XCTAssertTrue(log.contains { $0.contains("renewal failed, keeping the current one") })

        clock.advance(2.5)
        try await p.prepare(for: api)
        XCTAssertEqual(provider.calls, 3, "asked again after 2 s")
        clock.advance(2.5)
        try await p.prepare(for: api)
        XCTAssertEqual(provider.calls, 3, "the second failure in a row waits 4 s")

        provider.failure = nil
        clock.advance(2)
        try await p.prepare(for: api)
        XCTAssertEqual(provider.calls, 4)
        let renewed = await jwtCookie(in: store)
        XCTAssertNotEqual(renewed, first)

        // A temporary failure with no valid JWT left fails the preparation, and deletes the cookie.
        provider.failure = ApproovCookieError.transientFetch("no network")
        clock.advance(600)
        do { try await p.prepare(for: api); XCTFail("an expired JWT must not be kept") } catch {}
        let gone = await jwtCookie(in: store)
        XCTAssertNil(gone)
    }

    @MainActor func testARejectedAttestationDeletesTheJWTAndBacksOff() async throws {
        let (store, _) = liveStore()
        let (provider, clock) = (TestProvider(), TestClock())
        let p = makePublisher(provider: provider, clock: clock, store: store)
        try await p.prepare()
        clock.advance(275)
        provider.failure = ApproovCookieError.attestationRejected(arc: "", reasons: "")
        for _ in 0..<2 {
            do { try await p.prepare(for: api); XCTFail("a rejected attestation fails the preparation") }
            catch ApproovCookieError.attestationRejected {}
            let token = await jwtCookie(in: store)
            XCTAssertNil(token)
        }
        XCTAssertEqual(provider.calls, 2, "the second request waits out the retry delay")
        provider.failure = nil
        clock.advance(3)
        try await p.prepare(for: api)
        XCTAssertEqual(provider.calls, 3)
        let renewed = await jwtCookie(in: store)
        XCTAssertNotNil(renewed)
    }

    @MainActor func testARenewalThatFailsAfterTheJWTExpiredFailsThePreparation() async throws {
        let (store, _) = liveStore()
        let (provider, clock) = (TestProvider(), TestClock())
        let p = makePublisher(provider: provider, clock: clock, store: store)
        try await p.prepare()
        clock.advance(290)                                  // 10 s left when the renewal starts
        provider.failure = ApproovCookieError.transientFetch("no network")
        provider.duringFetch = { clock.advance(20) }        // and the attestation takes 20 s to fail
        do { try await p.prepare(for: api); XCTFail("a JWT that expired meanwhile must not be kept") } catch {}
        XCTAssertEqual(provider.calls, 2)
    }

    @MainActor func testAJWTAlreadyExpiringOnArrivalIsAFailedFetchAndNotPublished() async throws {
        // A device clock far ahead of the issuer, with a JWT that has no iat: every fetch gives an expired JWT.
        let (store, _) = liveStore()
        let clock = TestClock()
        var calls = 0
        var configuration = ApproovCookieConfiguration(protectedHosts: ["api.example.com"])
        configuration.log = { _ in }
        let p = ApproovCookiePublisher(dataStore: store, configuration: configuration) { _ in
            calls += 1
            return jws(["exp": Date().timeIntervalSince1970 - 3600])
        }
        p.now = { clock.now }
        for _ in 0..<5 { do { try await p.prepare(for: api); XCTFail("an expired JWT must not be published") } catch {} }
        XCTAssertEqual(calls, 1, "a clock that is ahead must not cost an attestation per request")
        let published = await jwtCookie(in: store)
        XCTAssertNil(published)
    }

    // MARK: status

    @MainActor func testARejectedDeviceGetsACallPerAttestationNotPerRequestThenActive() async throws {
        var statuses: [ApproovCookieStatus] = []
        var log: [String] = []
        let (store, _) = liveStore()
        let (provider, clock) = (TestProvider(), TestClock())
        let p = makePublisher(provider: provider, clock: clock, store: store) {
            $0.onStatus = { statuses.append($0) }
            $0.log = { log.append($0) }
        }
        for round in 0..<3 {                                // each round waits out the retry delay: a new attestation
            provider.failure = ApproovCookieError.attestationRejected(arc: "ARC\(round + 1)", reasons: "root")   // a new ARC each time
            for _ in 0..<5 { do { try await p.prepare(for: api); XCTFail("rejected") } catch ApproovCookieError.attestationRejected {} }
            clock.advance(31)
            XCTAssertEqual(provider.calls, round + 1)
        }
        await mainQueueDrained()
        XCTAssertEqual(statuses.map(\.kind), [.rejected, .rejected, .rejected], "one call per attestation, not per request")
        XCTAssertEqual(statuses.map(\.arc), ["ARC1", "ARC2", "ARC3"])
        XCTAssertEqual(statuses.first?.sdkStatus, "REJECTED")
        XCTAssertEqual(statuses.first?.rejectionReasons, "root")
        XCTAssertEqual(log.filter { $0.contains("attestation rejected") }.count, 3)
        XCTAssertTrue(log.contains { $0.contains("ARC ARC1") && $0.contains("reasons root") }, "\(log)")

        provider.failure = nil
        try await p.prepare(for: api)                       // passes
        try await p.prepare(for: api)
        clock.advance(280)                                  // due for renewal
        try await p.prepare(for: api)                       // a renewal that passes is not reported
        await mainQueueDrained()
        XCTAssertEqual(statuses.map(\.kind), [.rejected, .rejected, .rejected, .active])
        XCTAssertEqual(provider.calls, 5)
        let token = await jwtCookie(in: store)
        XCTAssertNotNil(token, "the device that passes again gets the cookie")
    }

    @MainActor func testUnavailableAndFailedAreReportedPerAttestationWithTheSDKStatus() async throws {
        var statuses: [ApproovCookieStatus] = []
        let (store, _) = liveStore()
        let (provider, clock) = (TestProvider(), TestClock())
        let p = makePublisher(provider: provider, clock: clock, store: store) { $0.onStatus = { statuses.append($0) } }
        for reason in ["NO_NETWORK", "POOR_NETWORK"] {
            provider.failure = ApproovCookieError.transientFetch(reason)
            do { try await p.prepare(for: api); XCTFail("no JWT") } catch {}
            do { try await p.prepare(for: api); XCTFail("no JWT") } catch {}   // in the wait: no attestation, no call
            clock.advance(31)
        }
        provider.failure = ApproovCookieError.fetchFailed("DISABLED")
        do { try await p.prepare(for: api); XCTFail("no JWT") } catch {}
        await mainQueueDrained()
        XCTAssertEqual(statuses.map(\.kind), [.unavailable, .unavailable, .failed])
        XCTAssertEqual(statuses.map(\.sdkStatus), ["NO_NETWORK", "POOR_NETWORK", "DISABLED"])
        XCTAssertEqual(provider.calls, 3)
    }

    @MainActor func testClearForgetsTheStatusSoTheNextRejectionIsReportedAgain() async throws {
        var statuses: [ApproovCookieStatus] = []
        let (store, _) = liveStore()
        let (provider, clock) = (TestProvider(), TestClock())
        let p = makePublisher(provider: provider, clock: clock, store: store) { $0.onStatus = { statuses.append($0) } }
        provider.failure = ApproovCookieError.attestationRejected(arc: "", reasons: "")
        do { try await p.prepare(for: api) } catch {}
        await p.clear()
        clock.advance(31)
        do { try await p.prepare(for: api) } catch {}
        await mainQueueDrained()
        XCTAssertEqual(statuses.map(\.kind), [.rejected, .rejected])
    }

    // MARK: clear

    @MainActor func testClearDuringAnAttestationDiscardsItsResult() async throws {
        let (store, _) = liveStore()
        let provider = TestProvider()
        let entered = DispatchSemaphore(value: 0), proceed = DispatchSemaphore(value: 0)
        var first = true
        provider.duringFetch = { if first { first = false; entered.signal(); proceed.wait() } }
        let p = makePublisher(hosts: ["a.example.com", "b.example.com"], provider: provider, store: store)
        async let preparation: Void = p.prepare()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in DispatchQueue.global().async { entered.wait(); c.resume() } }
        async let cleared: Void = p.clear()
        proceed.signal()
        await cleared
        do { try await preparation; XCTFail("a cleared preparation must not report success") } catch {}
        let left = await jwtCookies(in: store)
        XCTAssertEqual(left.count, 0)
        try await p.prepare()
        let again = await jwtCookies(in: store)
        XCTAssertEqual(again.count, 2, "the next preparation publishes as usual")
        XCTAssertEqual(provider.calls, 2)
    }

    @MainActor func testClearDeletesTheCookiesAndForgetsTheJWT() async throws {
        let (store, _) = liveStore()
        let provider = TestProvider()
        let p = makePublisher(provider: provider, store: store)
        try await p.prepare()
        await store.httpCookieStore.setCookie(HTTPCookie(properties: [.name: "__Host-Approov-Token", .value: "other", .domain: "other.example.com", .path: "/", .secure: "TRUE"])!)
        await p.clear()
        let left = await jwtCookies(in: store)
        XCTAssertEqual(left.map(\.domain), ["other.example.com"], "only the cookies of the protected hosts")
        try await p.prepare()
        XCTAssertEqual(provider.calls, 2)
    }

    // MARK: cookie binding

    @MainActor func testCookieBindingFollowsTheSessionCookie() async throws {
        let (store, _) = liveStore()
        let provider = TestProvider()
        let p = makePublisher(binding: .cookie("sess"), provider: provider, store: store)

        // No session yet: one unbound JWT, however many requests ask.
        async let a: Void = p.prepare(for: api)
        async let b: Void = p.prepare(for: api)
        _ = try await (a, b)
        try await p.prepare(for: api)
        XCTAssertEqual(provider.payloads, ["{}"])

        // Login: the JWT for the new session is in the store before the preparation returns.
        await store.httpCookieStore.setCookie(sessionCookie("session-one-padding-padding-0123456789abcdefghij"))
        try await p.prepare(for: api)
        let first = await jwtCookie(in: store)
        XCTAssertEqual(bind(of: first), "0123456789abcdefghij")
        try await p.prepare(for: api)
        XCTAssertEqual(provider.calls, 2, "an unchanged session costs no attestation")

        // Session change, then logout.
        await store.httpCookieStore.setCookie(sessionCookie("session-two-padding-padding-ABCDEFGHIJ0123456789"))
        try await p.prepare(for: api)
        let second = await jwtCookie(in: store)
        XCTAssertEqual(bind(of: second), "ABCDEFGHIJ0123456789")
        await store.httpCookieStore.setCookie(sessionCookie("", expires: Date(timeIntervalSinceNow: -60)))
        try await p.prepare(for: api)
        let loggedOut = await jwtCookie(in: store)
        XCTAssertNil(bind(of: loggedOut))
        XCTAssertEqual(provider.calls, 4)
    }

    @MainActor func testASessionValueTooShortToBindLeavesTheJWTUnbound() async throws {
        let (store, _) = liveStore()
        let provider = TestProvider()
        let p = makePublisher(binding: .cookie("sess"), provider: provider, store: store)
        await store.httpCookieStore.setCookie(sessionCookie("0123456abcdefgh"))      // 15 characters
        try await p.prepare(for: api)
        let token = await jwtCookie(in: store)
        XCTAssertNotNil(token)
        XCTAssertNil(bind(of: token))
        XCTAssertEqual(provider.payloads, ["{}"])
    }

    @MainActor func testARequestArrivingDuringAPreparationSeesTheNewSession() async throws {
        let (store, _) = liveStore()
        let provider = TestProvider()
        provider.duringFetch = { Thread.sleep(forTimeInterval: 0.3) }
        let p = makePublisher(binding: .cookie("sess"), provider: provider, store: store)
        async let early: Void = p.prepare(for: api)
        try await Task.sleep(nanoseconds: 100_000_000)      // the first preparation is fetching
        await store.httpCookieStore.setCookie(sessionCookie("session-one-padding-padding-0123456789abcdefghij"))
        try await p.prepare(for: api)                       // must not be answered with the unbound JWT
        try await early
        let token = await jwtCookie(in: store)
        XCTAssertEqual(bind(of: token), "0123456789abcdefghij")
    }

    @MainActor func testTheCallerGetsTheNewSessionWhenItChangesDuringTheAttestation() async throws {
        let (store, _) = liveStore()
        let old = String(repeating: "a", count: 40), new = String(repeating: "b", count: 40)
        let provider = TestProvider()
        let started = expectation(description: "attestation for the old session")
        let resume = DispatchSemaphore(value: 0)
        provider.duringFetch = { [unowned provider] in
            if provider.payloads.last?.contains(String(old.suffix(20))) == true { started.fulfill(); _ = resume.wait(timeout: .now() + 30) }
        }
        let p = makePublisher(binding: .cookie("sess"), provider: provider, store: store)
        await store.httpCookieStore.setCookie(sessionCookie(old))
        async let prepared: Void = p.prepare(for: api)
        await fulfillment(of: [started], timeout: 30)
        await store.httpCookieStore.setCookie(sessionCookie(new))
        resume.signal()
        try await prepared
        let token = await jwtCookie(in: store)
        XCTAssertEqual(bind(of: token), String(new.suffix(20)))
        XCTAssertEqual(provider.calls, 2)
    }

    @MainActor func testASessionThatKeepsChangingLeavesNoCookie() async throws {
        let (store, _) = liveStore()
        let provider = TestProvider()
        var n = 0
        // Every attestation ends with a new session value, as a session store that writes one with every response.
        provider.duringFetch = {
            n += 1
            let value = "session-padding-padding-padding-value-\(n)-0123456789", done = DispatchSemaphore(value: 0)
            DispatchQueue.main.async { Task { @MainActor in await store.httpCookieStore.setCookie(sessionCookie(value)); done.signal() } }
            done.wait()
        }
        let p = makePublisher(binding: .cookie("sess"), provider: provider, store: store)
        await store.httpCookieStore.setCookie(sessionCookie("session-padding-padding-padding-value-0-0123456789"))
        do { try await p.prepare(for: api); XCTFail("a session that changes during every attestation") } catch ApproovCookieError.publication {}
        XCTAssertEqual(provider.calls, 3)
        let left = await jwtCookie(in: store)
        XCTAssertNil(left, "no cookie rather than a wrong one")
    }

    @MainActor func testAPreparationWithoutAURLBindsForTheLastRequest() async throws {
        let (store, _) = liveStore()
        let provider = TestProvider()
        let p = makePublisher(binding: .cookie("sess"), provider: provider, store: store)
        await store.httpCookieStore.setCookie(sessionCookie("session-one-padding-padding-0123456789abcdefghij", path: "/app"))
        try await p.prepare(for: URL(string: "https://api.example.com/app/cart")!)
        try await p.prepare()       // what the timer and the cookie observer call
        let token = await jwtCookie(in: store)
        XCTAssertEqual(bind(of: token), "0123456789abcdefghij", "a preparation without a URL must not unbind the JWT")
        XCTAssertEqual(provider.calls, 1)
    }

    @MainActor func testAfterAFailedFetchOnlyANewSessionIsTriedAtOnce() async throws {
        let (store, _) = liveStore()
        let (provider, clock) = (TestProvider(), TestClock())
        provider.failure = ApproovCookieError.attestationRejected(arc: "", reasons: "")
        let p = makePublisher(binding: .cookie("sess"), provider: provider, clock: clock, store: store)
        do { try await p.prepare(for: api); XCTFail("failing") } catch {}
        for _ in 0..<4 { do { try await p.prepare(for: api); XCTFail("failing") } catch {} }
        XCTAssertEqual(provider.calls, 1, "no attestation per request while the fetch fails")
        await store.httpCookieStore.setCookie(sessionCookie("session-one-padding-padding-0123456789abcdefghij"))
        do { try await p.prepare(for: api); XCTFail("failing") } catch {}
        XCTAssertEqual(provider.calls, 2, "a login is worth an attempt at once")
        provider.failure = nil
        clock.advance(2.5)
        try await p.prepare(for: api)
        XCTAssertEqual(provider.calls, 3)
        let token = await jwtCookie(in: store)
        XCTAssertEqual(bind(of: token), "0123456789abcdefghij")
    }

    // MARK: header binding

    @MainActor func testHeaderBindingFollowsTheHeaderValueThePageSends() async throws {
        let (store, _) = liveStore()
        let provider = TestProvider()
        let p = makePublisher(binding: .header("Authorization", pageOrigins: ["https://shop.example.com"]), provider: provider, store: store)
        try await p.prepare()
        var token = await jwtCookie(in: store)
        XCTAssertNil(bind(of: token), "before the first header: an unbound JWT")
        try await p.prepare(for: api, headerBinding: "abcdefghij0123456789")
        token = await jwtCookie(in: store)
        XCTAssertEqual(bind(of: token), "abcdefghij0123456789")
        try await p.prepare(for: api)                                           // a request without the header
        try await p.prepare(for: api, headerBinding: "abcdefghij0123456789")    // the same value again
        XCTAssertEqual(provider.calls, 2)
        token = await jwtCookie(in: store)
        XCTAssertEqual(bind(of: token), "abcdefghij0123456789", "a request without the header keeps the bound JWT")
        try await p.prepare(for: api, headerBinding: "ABCDEFGHIJ9876543210")
        token = await jwtCookie(in: store)
        XCTAssertEqual(bind(of: token), "ABCDEFGHIJ9876543210", "another value rebinds")
        XCTAssertEqual(provider.calls, 3)
        try await p.prepare()
        XCTAssertEqual(provider.calls, 3)
    }

    @MainActor func testHeaderValuesQueuedTogetherGetAPreparationEachInOrder() async throws {
        let (store, _) = liveStore()
        let provider = TestProvider()
        let entered = DispatchSemaphore(value: 0), proceed = DispatchSemaphore(value: 0)
        var first = true
        provider.duringFetch = { if first { first = false; entered.signal(); proceed.wait() } }
        let p = makePublisher(binding: .header("Authorization", pageOrigins: ["https://shop.example.com"]), provider: provider, store: store)
        async let running: Void = p.prepare()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in DispatchQueue.global().async { entered.wait(); c.resume() } }
        // Asked for in this order while the first preparation runs (the completion form keeps the order).
        let answered = expectation(description: "four answers")
        answered.expectedFulfillmentCount = 4
        var failures = 0
        for value in ["AAAAAAAAAAAAAAAAAAAA", "BBBBBBBBBBBBBBBBBBBB", "AAAAAAAAAAAAAAAAAAAA", nil] {
            p.prepare(for: api, headerBinding: value) { result in
                if case .failure = result { failures += 1 }
                answered.fulfill()
            }
        }
        proceed.signal()
        try await running
        await fulfillment(of: [answered], timeout: 60)
        XCTAssertEqual(failures, 0)
        XCTAssertEqual(provider.payloads, ["{}", #"{"bind":"AAAAAAAAAAAAAAAAAAAA"}"#, #"{"bind":"BBBBBBBBBBBBBBBBBBBB"}"#])
        let token = await jwtCookie(in: store)
        XCTAssertEqual(bind(of: token), "BBBBBBBBBBBBBBBBBBBB")
    }

    @MainActor func testHeaderBindingBacksOffPerValue() async throws {
        let (store, _) = liveStore()
        let (provider, clock) = (TestProvider(), TestClock())
        let p = makePublisher(binding: .header("Authorization", pageOrigins: ["https://shop.example.com"]), provider: provider, clock: clock, store: store)
        provider.failure = ApproovCookieError.attestationRejected(arc: "", reasons: "")
        do { try await p.prepare(for: api, headerBinding: "AAAAAAAAAAAAAAAAAAAA"); XCTFail("failing") } catch {}
        do { try await p.prepare(for: api, headerBinding: "AAAAAAAAAAAAAAAAAAAA"); XCTFail("failing") } catch {}
        do { try await p.prepare(for: api); XCTFail("a request without the header waits too") } catch {}
        XCTAssertEqual(provider.calls, 1)
        provider.failure = nil
        try await p.prepare(for: api, headerBinding: "BBBBBBBBBBBBBBBBBBBB")
        XCTAssertEqual(provider.calls, 2, "another value is tried at once")
    }

    /// iOS only: a prepared request leaves after the page script hears back, so the cookie must stay on its value until
    /// the request has its response.
    @MainActor func testANewHeaderValueWaitsForTheRequestsOfThePreviousOne() async throws {
        let (store, _) = liveStore()
        let provider = TestProvider()
        let p = makePublisher(binding: .header("Authorization", pageOrigins: ["https://shop.example.com"]), provider: provider, store: store)
        try await p.prepare(for: api, headerBinding: "AAAAAAAAAAAAAAAAAAAA", hold: "a1")
        try await p.prepare(for: api, headerBinding: "AAAAAAAAAAAAAAAAAAAA", hold: "a2")
        XCTAssertEqual(provider.calls, 1, "the same value does not wait")
        var switched = false
        let rotation = Task { @MainActor in try await p.prepare(for: api, headerBinding: "BBBBBBBBBBBBBBBBBBBB", hold: "b1"); switched = true }
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertFalse(switched, "two requests for the old value are still on their way")
        XCTAssertEqual(provider.calls, 1)
        p.releaseHold("a1")
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertFalse(switched)
        p.releaseHold("a2")
        try await rotation.value
        XCTAssertEqual(provider.calls, 2)
        let token = await jwtCookie(in: store)
        XCTAssertEqual(bind(of: token), "BBBBBBBBBBBBBBBBBBBB")
        try await p.prepare(for: api)
        XCTAssertEqual(provider.calls, 2, "a request without the header does not wait and keeps the binding")
    }

    @MainActor func testAHoldEndsAfterFiveSeconds() async throws {
        let (store, _) = liveStore()
        let (provider, clock) = (TestProvider(), TestClock())
        let p = makePublisher(binding: .header("Authorization", pageOrigins: ["https://shop.example.com"]), provider: provider, clock: clock, store: store)
        try await p.prepare(for: api, headerBinding: "AAAAAAAAAAAAAAAAAAAA", hold: "lost")     // a page that went away
        clock.advance(4)
        let rotation = Task { @MainActor in try await p.prepare(for: api, headerBinding: "BBBBBBBBBBBBBBBBBBBB") }
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(provider.calls, 1)
        clock.advance(1.5)
        try await rotation.value
        XCTAssertEqual(provider.calls, 2)
    }

    // MARK: timers and the cookie observer

    @MainActor func testTheRenewalTimerReplacesTheJWTWhileAViewIsAttached() async throws {
        let (store, view) = liveStore()
        let (provider, clock) = (TestProvider(), TestClock())
        let p = makePublisher(provider: provider, clock: clock, store: store)
        try await p.prepare()
        let first = await jwtCookie(in: store)
        clock.advance(269)                 // the renewal is due in 1 s by the publisher's clock
        p.attach(to: view)
        try await p.prepare()
        clock.advance(2)                   // only the timer can make the next fetch
        for _ in 0..<300 where provider.calls < 2 { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertEqual(provider.calls, 2)
        var second = first
        for _ in 0..<300 where second == first { try await Task.sleep(nanoseconds: 100_000_000); second = await jwtCookie(in: store) }
        XCTAssertNotEqual(second, first)
        p.detach(from: view)
        clock.advance(300)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(provider.calls, 2, "no timer without an attached view")
    }

    @MainActor func testNoTimerRunsWithoutAnAttachedView() async throws {
        let (store, _) = liveStore()
        let (provider, clock) = (TestProvider(), TestClock())
        provider.lifetime = 4                  // renewal due after 2 s
        let p = makePublisher(provider: provider, clock: clock, store: store)
        try await p.prepare()
        clock.advance(10)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(provider.calls, 1)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(provider.calls, 1, "nor when the app comes to the foreground")
    }

    @MainActor func testTimersStopWhenTheLastWebViewIsReleasedWithoutDetach() async throws {
        let (store, _) = liveStore()
        let (provider, clock) = (TestProvider(), TestClock())
        provider.lifetime = 4                   // the renewal timer fires after about 2 s
        let p = makePublisher(provider: provider, clock: clock, store: store)
        try await { @MainActor in
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = store
            p.attach(to: WKWebView(frame: .zero, configuration: configuration))
            try await p.prepare()
        }()
        XCTAssertEqual(provider.calls, 1)
        clock.advance(10)                       // a preparation would now fetch
        try await Task.sleep(nanoseconds: 3_000_000_000)
        XCTAssertEqual(provider.calls, 1, "the WebView is gone: the timer stops instead of attesting")
    }

    @MainActor func testTheJWTFollowsTheSessionCookieWithoutAnyRequest() async throws {
        let (store, view) = liveStore()
        let provider = TestProvider()
        let p = makePublisher(binding: .cookie("sess"), provider: provider, store: store) { $0.sessionPollInterval = 0.25 }
        p.attach(to: view)
        try await p.prepare()
        try await Task.sleep(nanoseconds: 1_600_000_000)    // the observer check runs a second after the first write
        await store.httpCookieStore.setCookie(sessionCookie("session-one-padding-padding-0123456789abcdefghij"))
        let bound = try await waitForBinding(in: store)
        XCTAssertEqual(bound, "0123456789abcdefghij", "through the observer where it fires, polling where it does not")
        XCTAssertTrue(p.stats.observerEvents > 0 || p.stats.sessionPolls > 0)
        p.detach(from: view)
    }

    @MainActor func testASilentObserverIsFoundAndTheSessionCookieIsPolled() async throws {
        var log: [String] = []
        let (store, view) = liveStore()
        let provider = TestProvider()
        let p = makePublisher(binding: .cookie("sess"), provider: provider, store: store) {
            $0.sessionPollInterval = 0.25
            $0.log = { log.append($0) }
        }
        p.ignoreObserverForTesting = true           // as on a non-persistent store of iOS 18.6 and 26.2
        p.attach(to: view)
        try await p.prepare()
        try await Task.sleep(nanoseconds: 1_600_000_000)
        await store.httpCookieStore.setCookie(sessionCookie("session-two-padding-padding-ABCDEFGHIJ0123456789"))
        let bound = try await waitForBinding(in: store)
        XCTAssertEqual(bound, "ABCDEFGHIJ0123456789")
        XCTAssertEqual(p.stats.observerEvents, 0)
        XCTAssertGreaterThan(p.stats.sessionPolls, 0)
        XCTAssertEqual(log.filter { $0.contains("observer is silent") }.count, 1)
        let fetches = provider.calls
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(provider.calls, fetches, "polling an unchanged session costs no attestation")
        p.detach(from: view)
        let polls = p.stats.sessionPolls
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertEqual(p.stats.sessionPolls, polls, "polling stops with the last view")
    }

    /// A JWT already in the store when observing begins (written before attach, or by an earlier launch) is written
    /// once more, so the observer is still tested.
    @MainActor func testTheObserverIsTestedWhenObservingBeginsAfterTheFirstWrite() async throws {
        let (store, view) = liveStore()
        let provider = TestProvider()
        let p = makePublisher(binding: .cookie("sess"), provider: provider, store: store) { $0.sessionPollInterval = 0.25 }
        p.ignoreObserverForTesting = true
        try await p.prepare()
        XCTAssertEqual(p.stats.cookieWrites, 1)
        p.attach(to: view)
        try await p.prepare()
        try await Task.sleep(nanoseconds: 1_600_000_000)
        await store.httpCookieStore.setCookie(sessionCookie("session-one-padding-padding-0123456789abcdefghij"))
        let bound = try await waitForBinding(in: store)
        XCTAssertEqual(bound, "0123456789abcdefghij")
        XCTAssertGreaterThan(p.stats.sessionPolls, 0)
        XCTAssertEqual(provider.calls, 2, "the extra write costs no attestation")
        p.detach(from: view)
    }

    @MainActor func testOnlyCookieBindingWatchesTheCookieStore() async throws {
        for binding in [nil, SessionBinding.header("Authorization", pageOrigins: ["https://shop.example.com"])] {
            let (store, view) = liveStore()
            let p = makePublisher(binding: binding, store: store) { $0.sessionPollInterval = 0.25 }
            p.ignoreObserverForTesting = true
            p.attach(to: view)
            try await p.prepare()
            try await Task.sleep(nanoseconds: 1_600_000_000)
            XCTAssertEqual(p.stats.sessionPolls, 0)
            p.detach(from: view)
        }
    }

    @MainActor private func waitForBinding(in store: WKWebsiteDataStore) async throws -> String? {
        var bound: String?
        for _ in 0..<200 where bound == nil {
            try await Task.sleep(nanoseconds: 100_000_000)
            bound = bind(of: await jwtCookie(in: store))
        }
        return bound
    }

    // MARK: navigation delegate

    @MainActor func testTheNavigationDelegateForwardsEveryCallbackTheInnerDelegateImplements() {
        final class Inner: NSObject, WKNavigationDelegate {
            var terminated = false
            func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { terminated = true }
        }
        let (store, _) = liveStore()
        let inner = Inner()
        let delegate = ApproovCookieNavigationDelegate(publisher: makePublisher(store: store), forward: inner)
        let terminate = #selector(WKNavigationDelegate.webViewWebContentProcessDidTerminate(_:))
        XCTAssertTrue(delegate.responds(to: terminate), "implemented by the inner delegate: reported and forwarded")
        XCTAssertFalse(delegate.responds(to: NSSelectorFromString("webView:didReceiveAuthenticationChallenge:completionHandler:")),
                       "implemented by nobody: WebKit keeps its default")
        XCTAssertTrue(delegate.responds(to: NSSelectorFromString("webView:decidePolicyForNavigationAction:preferences:decisionHandler:")))
        _ = delegate.perform(terminate, with: WKWebView(frame: .zero))
        XCTAssertTrue(inner.terminated)
    }

    /// WebKit records the callbacks a delegate implements when it is assigned. If the inner delegate is released later,
    /// those callbacks must still be answered, as WebKit answers them without a delegate.
    @MainActor func testCallbacksOfAReleasedInnerDelegateGetWebKitsDefaults() {
        final class Inner: NSObject, WKNavigationDelegate {
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {}
            func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                         completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) { completionHandler(.cancelAuthenticationChallenge, nil) }
        }
        let (store, _) = liveStore()
        var inner: Inner? = Inner()
        let delegate = ApproovCookieNavigationDelegate(publisher: makePublisher(store: store), forward: inner)
        let finish = NSSelectorFromString("webView:didFinishNavigation:")
        let challenge = NSSelectorFromString("webView:didReceiveAuthenticationChallenge:completionHandler:")
        XCTAssertTrue(delegate.responds(to: challenge))
        XCTAssertTrue(delegate.forwardingTarget(for: challenge) as AnyObject === inner)
        inner = nil
        XCTAssertNotNil(delegate.forwardingTarget(for: finish), "an object that answers, not nil: nil would crash")
        let target = delegate.forwardingTarget(for: challenge) as? NSObject
        XCTAssertTrue(target?.responds(to: challenge) == true)
        typealias Handler = @convention(block) (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        typealias Call = @convention(c) (NSObject, Selector, WKWebView, URLAuthenticationChallenge, Handler) -> Void
        var disposition: URLSession.AuthChallengeDisposition?
        let call = unsafeBitCast(target!.method(for: challenge), to: Call.self)
        let space = URLProtectionSpace(host: "api.example.com", port: 443, protocol: "https", realm: nil, authenticationMethod: nil)
        final class Sender: NSObject, URLAuthenticationChallengeSender {
            func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
            func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
            func cancel(_ challenge: URLAuthenticationChallenge) {}
        }
        let request = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil, previousFailureCount: 0, failureResponse: nil, error: nil, sender: Sender())
        call(target!, challenge, WKWebView(frame: .zero), request) { value, _ in disposition = value }
        XCTAssertEqual(disposition, .performDefaultHandling)
    }

    @MainActor func testANavigationWaitsForTheCookieFifteenSecondsAtMost() async throws {
        let (store, _) = liveStore()
        let provider = TestProvider()
        let release = DispatchSemaphore(value: 0)
        provider.duringFetch = { _ = release.wait(timeout: .now() + 30) }       // an attestation that hangs
        let p = makePublisher(provider: provider, store: store)
        let saved = ApproovCookiePublisher.navigationWait
        ApproovCookiePublisher.navigationWait = 0.5
        defer { ApproovCookiePublisher.navigationWait = saved }
        var allowed = 0
        p.prepareNavigation(to: api) { allowed += 1 }
        for _ in 0..<100 where allowed == 0 { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertEqual(allowed, 1, "the navigation goes ahead without the cookie")
        release.signal()
        try await p.prepare()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(allowed, 1, "and is allowed only once")
    }

    /// `WKWebView.navigationDelegate` is weak. `install(on:)` must leave a delegate on the WebView.
    @MainActor func testAnInstalledNavigationDelegateStaysOnTheWebView() {
        final class Inner: NSObject, WKNavigationDelegate {}
        let (store, _) = liveStore()
        let p = makePublisher(store: store)
        let inner = Inner()
        let webView = WKWebView(frame: .zero)
        autoreleasepool { _ = ApproovCookieNavigationDelegate(publisher: p, forward: inner).install(on: webView) }
        let installed = webView.navigationDelegate as? ApproovCookieNavigationDelegate
        XCTAssertNotNil(installed, "the delegate must outlive the statement that created it")
        XCTAssertTrue(installed?.forward === inner)
    }
}
