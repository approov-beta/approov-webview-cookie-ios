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

/// The page script, run in a WKWebView, with stand-ins for the network.
@MainActor final class PageHookTests: XCTestCase {
    private let origin = "https://shop.example.com"

    private final class Recorder: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
        var messages: [[String: Any]] = []
        var releases: [String] = []
        var loaded: (() -> Void)?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
            let body = message.body as? [String: Any] ?? [:]
            if let hold = body["release"] as? String { releases.append(hold); replyHandler(true, nil); return }
            messages.append(body)
            // As the publisher answers: a hold for a request that binds.
            replyHandler(body["bind"] == nil ? true : ["hold": "hold-\(messages.count)"], nil)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded?(); loaded = nil }
    }

    /// Stand-ins for the network: fetch answers with what the browser would have sent, XHR records what it sent.
    private let stubs = """
        window.__sent = 0;
        window.fetch = (input, init) => {
          window.__sent++;
          const headers = new Headers(init && init.headers !== undefined ? init.headers : input instanceof Request ? input.headers : undefined);
          return Promise.resolve({ url: input instanceof Request ? input.url : String(input), auth: headers.get('authorization') });
        };
        const sentXHR = [];
        XMLHttpRequest.prototype.send = function (body) {
          sentXHR.push(body);
          if (window.__headersOnly) {     // the response headers arrive, and the body keeps coming
            Object.defineProperty(this, 'readyState', { value: 2, configurable: true });
            this.dispatchEvent(new Event('readystatechange'));
            return;
          }
          this.dispatchEvent(new ProgressEvent('loadend'));
        };
        const settle = () => new Promise(resolve => setTimeout(resolve, 300));
        """

    @MainActor private func page(at origin: String, configure: (WKWebViewConfiguration) -> Void) async -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configure(configuration)
        let view = WKWebView(frame: .zero, configuration: configuration)
        let loader = Recorder()
        view.navigationDelegate = loader
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            loader.loaded = { c.resume() }
            view.loadHTMLString("<!doctype html><html><head></head><body></body></html>", baseURL: URL(string: origin + "/")!)
        }
        return view
    }

    /// Runs `script` after the stubs and the hook, in a page served from `origin`. Returns its JSON result and the
    /// messages native code received.
    @MainActor private func run(_ configuration: ApproovCookieConfiguration, at origin: String? = nil,
                                _ script: String) async throws -> (result: [String: Any], messages: [[String: Any]]) {
        let (result, messages, _) = try await runRecording(configuration, at: origin, script)
        return (result, messages)
    }

    @MainActor private func runRecording(_ configuration: ApproovCookieConfiguration, at origin: String? = nil,
                                         _ script: String) async throws -> (result: [String: Any], messages: [[String: Any]], releases: [String]) {
        let recorder = Recorder()
        let view = await page(at: origin ?? self.origin) {
            $0.userContentController.addScriptMessageHandler(recorder, contentWorld: .page, name: ApproovCookiePublisher.messageName)
        }
        let value = try await view.callAsyncJavaScript(stubs + ApproovCookiePublisher.hookScript(configuration) + script, arguments: [:], in: nil, contentWorld: .page)
        let data = try XCTUnwrap((value as? String)?.data(using: .utf8))
        return (try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any]), recorder.messages, recorder.releases)
    }

    private var headerBound: ApproovCookieConfiguration {
        ApproovCookieConfiguration(protectedHosts: ["api.example.com"], binding: .header("Authorization", pageOrigins: [origin]))
    }

    func testTheScriptIsSmall() {
        let lines = ApproovCookiePublisher.hookScript(headerBound).split(separator: "\n").count
        XCTAssertLessThan(lines, 120)
    }

    func testOnlyRequestsToProtectedHostsWaitForNativeCode() async throws {
        let configuration = ApproovCookieConfiguration(protectedHosts: ["api.example.com", "pay.example.com:8443", "web.example.com:443"])
        let (_, messages) = try await run(configuration, """
            await fetch('https://api.example.com/a');
            await fetch(new Request('https://pay.example.com:8443/b', { method: 'POST', body: 'x' }));
            await fetch('https://web.example.com/c');
            await fetch('https://pay.example.com/d');
            await fetch('http://api.example.com/e');
            await fetch('https://elsewhere.example.com/f');
            const asynchronous = new XMLHttpRequest(); asynchronous.open('GET', 'https://api.example.com/g'); asynchronous.send();
            const synchronous = new XMLHttpRequest(); synchronous.open('GET', 'https://api.example.com/h', false); synchronous.send();
            await settle();
            return JSON.stringify({ sent: sentXHR.length });
            """)
        XCTAssertEqual(messages.compactMap { $0["url"] as? String },
                       ["https://api.example.com/a", "https://pay.example.com:8443/b", "https://web.example.com/c", "https://api.example.com/g"],
                       "a synchronous XHR cannot wait, and other hosts, ports and schemes are not protected")
        XCTAssertTrue(messages.allSatisfy { $0["bind"] == nil }, "no binding without header binding")
    }

    func testTheDocumentBaseIsReadWhenTheRequestIsMade() async throws {
        let (result, messages) = try await run(ApproovCookieConfiguration(protectedHosts: ["api.example.com"]), """
            const base = document.createElement('base');
            document.head.appendChild(base);
            base.href = 'https://api.example.com/shop/';
            const response = fetch('cart');
            const xhr = new XMLHttpRequest();
            xhr.open('GET', 'profile');
            base.href = 'https://elsewhere.example/';
            xhr.send();
            const url = (await response).url;
            await settle();
            return JSON.stringify({ url });
            """)
        XCTAssertEqual(result["url"] as? String, "https://api.example.com/shop/cart")
        XCTAssertEqual(messages.compactMap { $0["url"] as? String }, ["https://api.example.com/shop/cart", "https://api.example.com/shop/profile"])
    }

    /// The script and native code must find the same suffix, the one the Android library and the WAF rule use.
    func testTheHeaderSuffixFollowsTheSameRuleAsNativeCode() async throws {
        let values = ["Bearer eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJ1c2VyIn0.signature-0123456789abcdefghij",
                      "Bearer abcdefghi",               // 16 characters: the shortest that binds
                      "Bearer abcdefgh",                // 15: none
                      "Basic dXNlcjpwYXNzd29yZA==",
                      "Bearer a, Bearer b-0123456789abcdef",  // two values joined: none
                      "Bearer  two-spaces-0123456789abcdef"]
        let json = String(data: try JSONSerialization.data(withJSONObject: values), encoding: .utf8)!
        let (_, messages) = try await run(headerBound, """
            for (const value of \(json)) await fetch('https://api.example.com/x', { headers: { Authorization: value } });
            return '{}';
            """)
        XCTAssertEqual(messages.count, values.count)
        for (value, message) in zip(values, messages) {
            let expected = value.contains(",") ? nil : ApproovCookiePublisher.bindingSuffix(of: value, length: 20)
            XCTAssertEqual(message["bind"] as? String, expected, value)
            if let expected { XCTAssertTrue(ApproovCookiePublisher.isHeaderBinding(expected, suffixLength: 20), value) }
        }
        XCTAssertEqual(messages[1]["bind"] as? String, "bcdefghi")
    }

    func testTheHeaderIsReadAsTheRequestWillCarryIt() async throws {
        let a = "Bearer token-a-padding-0123456789abcdefghij", b = "Bearer token-b-padding-0123456789ABCDEFGHIJ"
        let (_, messages) = try await run(headerBound, """
            await fetch('https://api.example.com/1', { headers: { AUTHORIZATION: '\(a)' } });
            await fetch(new Request('https://api.example.com/2', { headers: { Authorization: '\(a)' } }));
            await fetch(new Request('https://api.example.com/3', { headers: { Authorization: '\(a)' } }), { headers: { Authorization: '\(b)' } });
            await fetch(new Request('https://api.example.com/4', { headers: { Authorization: '\(a)' } }), { headers: {} });
            await fetch('https://api.example.com/5', { headers: [['authorization', '\(a)'], ['Authorization', '\(b)']] });
            const once = new XMLHttpRequest(); once.open('POST', 'https://api.example.com/6'); once.setRequestHeader('authorization', '\(b)'); once.send('x');
            const twice = new XMLHttpRequest(); twice.open('POST', 'https://api.example.com/7');
            twice.setRequestHeader('Authorization', '\(a)'); twice.setRequestHeader('Authorization', '\(b)'); twice.send('y');
            await fetch('https://api.example.com/8');
            await settle();
            return '{}';
            """)
        let binds = messages.map { $0["bind"] as? String ?? "-" }
        XCTAssertEqual(binds, ["0123456789abcdefghij",      // header names are case-insensitive
                               "0123456789abcdefghij",      // a Request object's headers
                               "0123456789ABCDEFGHIJ",      // init's headers replace the Request's
                               "-",                         // even when empty
                               "-",                         // two values joined by the browser
                               "0123456789ABCDEFGHIJ",      // XHR
                               "-",                         // XHR with the header set twice
                               "-"])                        // no header
    }

    /// Every hold goes back once the request has its answer, or when it never goes out.
    func testHoldsAreReturnedWhenTheResponseArrives() async throws {
        let value = "Bearer token-a-padding-0123456789abcdefghij"
        let (_, messages, releases) = try await runRecording(headerBound, """
            await fetch('https://api.example.com/1', { headers: { Authorization: '\(value)' } });
            await fetch('https://api.example.com/2');
            const xhr = new XMLHttpRequest(); xhr.open('GET', 'https://api.example.com/3'); xhr.setRequestHeader('Authorization', '\(value)'); xhr.send();
            const dropped = new XMLHttpRequest(); dropped.open('GET', 'https://api.example.com/4'); dropped.setRequestHeader('Authorization', '\(value)'); dropped.send();
            dropped.abort();
            await settle();
            return '{}';
            """)
        XCTAssertEqual(messages.count, 4)
        XCTAssertEqual(Set(releases), ["hold-1", "hold-3", "hold-4"], "the fetch, the XHR and the dropped XHR; the request without the header had none")
    }

    /// The browser trims a header value it sends. The script must find the suffix of that value.
    func testAnXHRHeaderValueIsTrimmedAsTheBrowserTrimsIt() async throws {
        let (_, messages) = try await run(headerBound, """
            const xhr = new XMLHttpRequest(); xhr.open('GET', 'https://api.example.com/1');
            xhr.setRequestHeader('Authorization', 'Bearer token-a-padding-0123456789abcdefghij\\r\\n'); xhr.send();
            await settle();
            return '{}';
            """)
        XCTAssertEqual(messages.first?["bind"] as? String, "0123456789abcdefghij")
    }

    /// A keepalive fetch, often sent while the page unloads, goes out at once.
    func testAKeepaliveFetchDoesNotWait() async throws {
        let (result, messages, releases) = try await runRecording(headerBound, """
            fetch('https://api.example.com/flush', { method: 'POST', body: 'x', keepalive: true, headers: { Authorization: 'Bearer token-a-padding-0123456789abcdefghij' } });
            const atOnce = window.__sent;
            fetch('https://api.example.com/normal');
            const normal = window.__sent - atOnce;
            await settle();
            return JSON.stringify({ atOnce, normal });
            """)
        XCTAssertEqual(result["atOnce"] as? Int, 1, "sent before native code answered")
        XCTAssertEqual(result["normal"] as? Int, 0, "an ordinary fetch waits for native code")
        XCTAssertEqual(messages.count, 2, "native code still prepares the cookie for the keepalive fetch")
        XCTAssertEqual(releases, ["hold-1"], "and the keepalive fetch's hold is returned at once")
    }

    /// An XHR returns its hold when the response headers arrive, not at the end of a long download.
    func testAnXHRReturnsItsHoldWhenTheResponseHeadersArrive() async throws {
        let value = "Bearer token-a-padding-0123456789abcdefghij"
        let (result, _, releases) = try await runRecording(headerBound, """
            window.__headersOnly = true;
            const xhr = new XMLHttpRequest();
            xhr.open('GET', 'https://api.example.com/download');
            xhr.setRequestHeader('Authorization', '\(value)');
            xhr.send();
            await settle();
            return JSON.stringify({ state: xhr.readyState });
            """)
        XCTAssertEqual(result["state"] as? Int, 2)
        XCTAssertEqual(releases, ["hold-1"])
    }

    func testHeaderBindingOnlyRunsInPagesOfTheAllowedOrigins() async throws {
        let (_, messages) = try await run(headerBound, at: "https://elsewhere.example.com", """
            await fetch('https://api.example.com/x', { headers: { Authorization: 'Bearer token-0123456789abcdefghij' } });
            return '{}';
            """)
        XCTAssertTrue(messages.isEmpty)
    }

    /// `send()` then `abort()`, and `send()` then a new `open()` and `send()`, before native code has replied.
    func testAnXHRThePageAbortsOrReopensWhileItWaitsIsDropped() async throws {
        for configuration in [ApproovCookieConfiguration(protectedHosts: ["api.example.com"]), headerBound] {
            let (result, _) = try await run(configuration, """
                const events = [];
                const aborted = new XMLHttpRequest();
                aborted.addEventListener('abort', () => events.push('abort'));
                aborted.addEventListener('loadend', () => events.push('loadend'));
                aborted.open('POST', 'https://api.example.com/x'); aborted.setRequestHeader('Authorization', 'Bearer t-0123456789abcdef'); aborted.send('cancelled');
                aborted.abort();
                const reopened = new XMLHttpRequest();
                reopened.open('POST', 'https://api.example.com/x'); reopened.send('first');
                reopened.open('POST', 'https://api.example.com/x'); reopened.send('second');
                let twice = 'no error';
                try { reopened.send('third'); } catch (error) { twice = error.name; }
                await settle();
                return JSON.stringify({ events, twice, sent: sentXHR });
                """)
            XCTAssertEqual(result["sent"] as? [String], ["second"], "an aborted request and the first send of a reopened one never go out")
            XCTAssertEqual(result["events"] as? [String], ["abort", "loadend"], "the page hears that its request was aborted")
            XCTAssertEqual(result["twice"] as? String, "InvalidStateError", "a second send() while the first one waits")
        }
    }

    // MARK: with the publisher

    /// A page can call the handler itself, so a failed preparation answers without the error. The ARC and rejection
    /// reasons of a rejected attestation never reach page script.
    func testAFailedPreparationTellsThePageNothingButThatItFailed() async throws {
        let (store, _) = liveStore()
        let provider = TestProvider()
        provider.failure = ApproovCookieError.attestationRejected(arc: "SECRET-ARC", reasons: "root")
        let publisher = makePublisher(provider: provider, store: store)
        let shop = await page(at: origin) { configuration in
            configuration.websiteDataStore = store
            publisher.installHook(in: configuration.userContentController)
        }
        let answer = try await shop.callAsyncJavaScript("""
            try { await window.webkit.messageHandlers.approovCookiePrepare.postMessage({ url: 'https://api.example.com/' }); return 'prepared'; }
            catch (error) { return String(error.message || error); }
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(answer as? String, "not prepared")
        XCTAssertEqual(provider.calls, 1)
    }

    /// From the page's fetch to the JWT in the store: the publisher binds the JWT to the header the page sends, and
    /// only for pages of the allowed origins.
    func testThePublisherBindsTheJWTToTheHeaderThePageSends() async throws {
        let (store, _) = liveStore()
        let provider = TestProvider()
        let publisher = makePublisher(binding: .header("Authorization", pageOrigins: [origin]), provider: provider, store: store)
        func view(at origin: String) async -> WKWebView {
            await page(at: origin) { configuration in
                configuration.websiteDataStore = store
                configuration.userContentController.addUserScript(WKUserScript(source: "window.fetch = () => Promise.resolve('sent');",
                                                                               injectionTime: .atDocumentStart, forMainFrameOnly: false))
                publisher.installHook(in: configuration.userContentController)
            }
        }
        let shop = await view(at: origin)
        let sent = try await shop.callAsyncJavaScript("""
            return await fetch('https://api.example.com/v1/orders', { headers: { Authorization: 'Bearer token-a-padding-0123456789abcdefghij' } });
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(sent as? String, "sent")
        let token = await jwtCookie(in: store)
        XCTAssertEqual(bind(of: token), "0123456789abcdefghij")

        // A page of another origin cannot bind, even by calling the handler itself.
        let other = await view(at: "https://elsewhere.example.com")
        let answer = try await other.callAsyncJavaScript("""
            try { await window.webkit.messageHandlers.approovCookiePrepare.postMessage({ url: 'https://api.example.com/', bind: 'attacker-chosen-bind' }); return 'prepared'; }
            catch (error) { return String(error.message || error); }
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(answer as? String, "page origin not allowed")
        // Nor can an allowed page send a binding the script would never send.
        let invalid = try await shop.callAsyncJavaScript("""
            try { await window.webkit.messageHandlers.approovCookiePrepare.postMessage({ url: 'https://api.example.com/', bind: 'short' }); return 'prepared'; }
            catch (error) { return String(error.message || error); }
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(invalid as? String, "invalid binding")
        XCTAssertEqual(provider.calls, 1)
        _ = (shop, other)
    }
}
