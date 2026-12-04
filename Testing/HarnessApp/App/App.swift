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
import UIKit
import WebKit
import CryptoKit
// The harness injects its own Custom JWT providers through the internal SPI, as the Android harness does through
// HarnessPublishers. Apps use ApproovWebViewCookie.publisher.
@_spi(ApproovInternal) import ApproovWebViewCookieSDK
@_spi(ApproovInternal) import ApproovWebViewCookie

/// The device ID in mock JWTs, in Approov's format (base64 of 16 bytes).
let mockDeviceID = "aW9zLW1vY2stZGV2aWNlIQ=="

@main final class App: UIResponder, UIApplicationDelegate {}

final class HarnessScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    var harness: Harness?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let controller = UIViewController()
        window = UIWindow(windowScene: scene)
        window?.rootViewController = controller
        window?.makeKeyAndVisible()
        harness = Harness(controller: controller)
    }
}

// MARK: - Custom JWT providers

/// Mimics the SDK's Custom JWT contract: no cache, so every fetch costs an attestation (150 ms here) and returns a new
/// JWT with the claims of the payload it was given.
final class MockJWTProvider {
    let lifetime: TimeInterval
    private let lock = NSLock()
    private(set) var issued = 0
    init(lifetime: TimeInterval) { self.lifetime = lifetime }

    func fetch(_ payload: String) throws -> String {
        Thread.sleep(forTimeInterval: 0.15)
        var claims = (try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]) ?? [:]
        let iat = Int(Date().timeIntervalSince1970)
        claims["iss"] = "approov-webview-mock"; claims["iat"] = iat; claims["exp"] = iat + Int(lifetime); claims["did"] = mockDeviceID
        func b64(_ d: Data) -> String { d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
        let header = b64(Data(#"{"alg":"HS256","typ":"JWT"}"#.utf8))
        let body = b64(try JSONSerialization.data(withJSONObject: claims))
        let signature = b64(Data(HMAC<SHA256>.authenticationCode(for: Data("\(header).\(body)".utf8),
                                                                 using: SymmetricKey(data: Data("approov-webview-cookie-mock-secret".utf8)))))
        lock.lock(); issued += 1; lock.unlock()
        return "\(header).\(body).\(signature)"
    }
}

/// Custom JWTs from the real SDK, with the fetch statuses recorded for the result file.
final class RealJWTProvider {
    private(set) var statuses: [String] = []
    private let lock = NSLock()
    private let sdk = ApproovWebViewCookie.sdkJWTProvider()
    init(config: String, developmentKey: String?) throws {
        try ApproovWebViewCookie.initialize(config: config, developmentKey: developmentKey)
    }
    func fetch(_ payload: String) throws -> String {
        do { let token = try sdk(payload); lock.lock(); statuses.append("custom-jwt success"); lock.unlock(); return token }
        catch { lock.lock(); statuses.append("custom-jwt \(error)"); lock.unlock(); throw error }
    }
}

// MARK: - Harness

/// Modes: mock (unbound), mockPersistent, mockFile, mockHTML, mockMulti, mockBound (cookie binding), mockBoundPersistent,
/// mockHeader (Authorization binding), mockHeaderRace, mockRejected (attestation rejected, then passing), and the
/// real-SDK modes real, realBound, realHeader, realLong.
final class Harness: NSObject, WKScriptMessageHandler, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    var webView: WKWebView!
    var secondView: WKWebView?
    var publisher: ApproovCookiePublisher!
    var navigationDelegate: ApproovCookieNavigationDelegate!
    var mode = "mock"; var lifetime = 20.0; var loop = 45.0
    var mock: MockJWTProvider?; var real: RealJWTProvider?
    var bound: Bool { mode.contains("Bound") }       // bound to the session cookie "sess"
    var header: Bool { mode.contains("Header") }     // bound to the Authorization header
    var log: [String] = []; var finished = false
    var statuses: [ApproovCookieStatus] = []
    let api = "https://localhost:18843"

    init(controller: UIViewController) {
        super.init()
        let args = ProcessInfo.processInfo.arguments
        func arg(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.count > $0 + 1 ? args[$0 + 1] : nil } }
        mode = arg("--mode") ?? "mock"; lifetime = Double(arg("--lifetime") ?? "20") ?? 20; loop = Double(arg("--loop") ?? "45") ?? 45
        let isReal = mode.hasPrefix("real")
        var provider: (String) throws -> String
        if !isReal {
            let mock = MockJWTProvider(lifetime: lifetime)
            self.mock = mock
            provider = mock.fetch
        } else if let config = arg("--approov-config") {
            do {
                let real = try RealJWTProvider(config: config, developmentKey: arg("--approov-devkey"))
                self.real = real
                provider = real.fetch
            } catch {
                provider = { _ in throw error }
            }
        } else {
            provider = { _ in throw NSError(domain: "Harness", code: 2, userInfo: [NSLocalizedDescriptionKey: "real mode needs --approov-config"]) }
        }

        if mode == "mockRejected" {
            // A device whose first two attestations fail and the third passes (after retry waits of 2 s and 4 s). Counting
            // fetches, not time, keeps the page's first request inside the rejection however long the page takes to load.
            let passing = provider, lock = NSLock()
            var fetches = 0
            provider = { payload in
                lock.lock(); fetches += 1; let fetch = fetches; lock.unlock()
                if fetch <= 2 { throw ApproovCookieError.attestationRejected(arc: "harness-arc", reasons: "harness") }
                return try passing(payload)
            }
        }
        var config = ApproovCookieConfiguration(protectedHosts: ["localhost"])
        if bound { config.binding = .cookie("sess") }
        if header { config.binding = .header("Authorization", pageOrigins: [api]) }
        config.sameSite = mode.contains("File") ? .none : .strict
        let started = Date()
        config.log = { [weak self] line in
            let stamped = String(format: "%7.3f ", Date().timeIntervalSince(started)) + line
            DispatchQueue.main.async { self?.log.append(stamped) }
            print("[cookie] \(stamped)")
        }
        // As docs/how-it-works.md shows: tell the page each status, and each page that finishes loading the last one.
        config.onStatus = { [weak self] status in
            self?.statuses.append(status)
            self?.webView?.evaluateJavaScript(status.pageScript)
        }
        let store: WKWebsiteDataStore = mode.contains("Persistent") ? .default() : .nonPersistent()
        publisher = ApproovCookiePublisher(dataStore: store, configuration: config, provider: provider)
        navigationDelegate = ApproovCookieNavigationDelegate(publisher: publisher, forward: self)

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.userContentController.add(self, name: "harness")
        configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "harnessStats")
        let realLifetime = Double(arg("--real-lifetime") ?? "300") ?? 300
        let harnessConfig: [String: Any] = ["mode": mode, "loop": loop, "lifetime": isReal ? realLifetime : lifetime, "hook": "1", "universal": "0",
                                            "api": api, "binding": bound ? "1" : "0", "headerBinding": header]
        let json = String(data: try! JSONSerialization.data(withJSONObject: harnessConfig), encoding: .utf8)!
        configuration.userContentController.addUserScript(WKUserScript(source: "window.__harnessConfig = \(json);", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: controller.view.bounds, configuration: configuration)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        navigationDelegate.install(on: webView)
        controller.view.addSubview(webView)
        publisher.attach(to: webView)
        DispatchQueue.main.asyncAfter(deadline: .now() + loop + 150) { [weak self] in self?.save(["results": [["name": "deadline", "passed": false]], "observations": [:]]) }

        Task { @MainActor in
            // Optional in apps: prepare before the first load, so that the first image or script request carries the cookie.
            do { try await publisher.prepare() } catch { log.append("initial prepare failed: \(error)") }
            if mode.contains("File") {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("harness", isDirectory: true)
                try? FileManager.default.removeItem(at: dir)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let page = try! String(contentsOf: Bundle.main.url(forResource: "page", withExtension: "html")!, encoding: .utf8)
                    .replacingOccurrences(of: "/suite.js", with: "suite.js")
                try! page.write(to: dir.appendingPathComponent("page.html"), atomically: true, encoding: .utf8)
                try! FileManager.default.copyItem(at: Bundle.main.url(forResource: "suite", withExtension: "js")!, to: dir.appendingPathComponent("suite.js"))
                webView.loadFileURL(dir.appendingPathComponent("page.html"), allowingReadAccessTo: dir)
            } else if mode.contains("HTML") {
                let page = try! String(contentsOf: Bundle.main.url(forResource: "page", withExtension: "html")!, encoding: .utf8)
                webView.loadHTMLString(page, baseURL: URL(string: api + "/")!)
            } else {
                webView.load(URLRequest(url: URL(string: api + "/page")!))
            }
            if mode.contains("Multi") {
                let second = WKWebView(frame: .zero, configuration: { let c = WKWebViewConfiguration(); c.websiteDataStore = store; return c }())
                controller.view.addSubview(second)
                publisher.attach(to: second)
                navigationDelegate.install(on: second)
                second.load(URLRequest(url: URL(string: api + "/api/echo?case=multi-second-\(Int(Date().timeIntervalSince1970))")!))
                secondView = second
            }
        }
    }

    /// The suite's result.
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let json = message.body as? String, let data = json.data(using: .utf8),
              var body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        Task { @MainActor in
            if mode.contains("Multi"), let url = secondView?.url?.absoluteString, let range = url.range(of: "case=") {
                let caseId = String(url[range.upperBound...])
                let rows = try? await URLSession.shared.data(from: URL(string: api + "/requests?case=\(caseId)")!).0
                let records = rows.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
                let status = records.first?["tokenStatus"] as? String ?? "no record"
                var results = body["results"] as? [[String: Any]] ?? []
                results.append(["name": "second_webview_sharing_store_accepted", "passed": ["ok", "unverified"].contains(status), "actual": status])
                body["results"] = results
            }
            save(body)
        }
    }

    /// The publisher's counters, for the suite's race measurement.
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        replyHandler(["providerCalls": publisher.stats.providerCalls], nil)
    }

    func save(_ body: [String: Any]) {
        guard !finished else { return }; finished = true
        var result = body
        let stats = publisher.stats
        result["platform"] = "iOS"; result["osVersion"] = UIDevice.current.systemVersion; result["mode"] = mode
        result["publisherStats"] = ["prepares": stats.prepares, "providerCalls": stats.providerCalls, "cookieWrites": stats.cookieWrites]
        result["bindingStats"] = ["observerEvents": stats.observerEvents, "sessionPolls": stats.sessionPolls,
                                  "observerSilent": log.contains { $0.contains("observer is silent") }]
        result["mockTokensIssued"] = mock?.issued ?? 0
        if bound, let mock, var results = result["results"] as? [[String: Any]] {
            // Every Custom JWT fetch is an attestation: one per session change (the suite makes 11) and one per renewal,
            // which happens a quarter of the lifetime (at least 2 s) before expiry.
            let limit = 14 + Int((loop + 90) / (lifetime - max(2, min(30, lifetime * 0.25))))
            results.append(["name": "custom_jwt_fetches_bounded", "passed": mock.issued <= limit, "actual": mock.issued, "limit": limit])
            // The session changes of the suite must have reached native code by itself, not only through requests.
            let noticed = stats.observerEvents > 0 || stats.sessionPolls > 0
            results.append(["name": "cookie_store_watched_by_observer_or_polling", "passed": noticed, "observerEvents": stats.observerEvents, "sessionPolls": stats.sessionPolls])
            result["results"] = results
        }
        if mode == "mockRejected", var results = result["results"] as? [[String: Any]] {
            // Two rejected attestations, each reported once whatever the number of requests, then active once.
            let arc = statuses.first?.arc ?? "", names = statuses.map(\.name)
            results.append(["name": "status_reported_per_attestation", "passed": names == ["rejected", "rejected", "active"] && arc == "harness-arc",
                            "actual": names, "arc": arc])
            result["results"] = results
        }
        result["statuses"] = statuses.map(\.name)
        result["approovFetchStatuses"] = real?.statuses.suffix(12).map { $0 } ?? []
        result["publisherLog"] = (log.filter { $0.contains("observer is silent") || $0.contains("renewal failed") } + log.suffix(40)).map { $0 }
        let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("result.json")
        try! JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: file)
        print("HARNESS_COMPLETE \(mode) \(file.path)")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === self.webView, let status = statuses.last { webView.evaluateJavaScript(status.pageScript) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if webView === self.webView { save(["results": [["name": "navigation_failure", "passed": false, "error": String(describing: error)]], "observations": [:]]) }
    }
}
