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
import Foundation
import WebKit

extension ApproovCookiePublisher {
    /// For your own navigation delegate: call it from `webView(_:decidePolicyFor:decisionHandler:)`. It prepares the
    /// cookie before a navigation to a protected host, then allows the navigation.
    public func decidePolicy(for action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url, isProtected(url) else { decisionHandler(.allow); return }
        prepareNavigation(to: url) { decisionHandler(.allow) }
    }

    /// How long a navigation waits for the cookie at most, as long as the page script waits for a request.
    static var navigationWait: TimeInterval = 15

    /// Prepares the cookie for a navigation, then calls `then` on the main queue: when the cookie is ready, or after
    /// `navigationWait`, so that a slow attestation does not leave the user looking at a page that does not move.
    func prepareNavigation(to url: URL, then: @escaping () -> Void) {
        final class Once { var done = false }
        let once = Once()
        let finish = { DispatchQueue.main.async { if !once.done { once.done = true; then() } } }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.navigationWait, execute: finish)
        prepare(for: url) { _ in finish() }
    }
}

/// A navigation delegate that holds each navigation to a protected host until the cookie is ready, then hands the
/// decision to your own delegate, `forward`. Every other `WKNavigationDelegate` callback your delegate implements
/// (server-trust challenges, response policy, process termination, ...) is forwarded to it unchanged, and callbacks it
/// does not implement are reported as unimplemented, so WebKit keeps its defaults.
///
/// Set `forward` before the delegate goes onto a WebView: WebKit records which callbacks a delegate implements when it
/// is assigned. The WebView holds its delegate weakly, and this class holds `forward` weakly: use `install(on:)`, and
/// keep your own delegate alive. An app with its own policy logic can instead call
/// `publisher.decidePolicy(for:decisionHandler:)` from its delegate.
public final class ApproovCookieNavigationDelegate: NSObject, WKNavigationDelegate {
    public let publisher: ApproovCookiePublisher
    public weak var forward: WKNavigationDelegate?
    public init(publisher: ApproovCookiePublisher, forward: WKNavigationDelegate? = nil) { self.publisher = publisher; self.forward = forward }

    private static var installedKey: UInt8 = 0

    /// Makes this object the navigation delegate of `webView` and keeps it alive for as long as the WebView lives.
    /// `WKWebView.navigationDelegate` is a weak reference: a delegate that is only assigned to it, and stored
    /// nowhere else, is released at once and the WebView is left without a delegate.
    @MainActor @discardableResult public func install(on webView: WKWebView) -> Self {
        objc_setAssociatedObject(webView, &Self.installedKey, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        webView.navigationDelegate = self
        return self
    }

    private static let actionSelector = NSSelectorFromString("webView:decidePolicyForNavigationAction:decisionHandler:")
    private static let actionPreferencesSelector = NSSelectorFromString("webView:decidePolicyForNavigationAction:preferences:decisionHandler:")

    /// WebKit calls the preferences variant when the delegate implements it, so both variants live here and
    /// both prepare the cookie first, then let the inner delegate decide (either variant), else allow.
    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences, decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        prepared(for: navigationAction) { [weak self] in
            guard let forward = self?.forward else { return decisionHandler(.allow, preferences) }
            if forward.responds(to: Self.actionPreferencesSelector) {
                forward.webView?(webView, decidePolicyFor: navigationAction, preferences: preferences, decisionHandler: decisionHandler)
            } else if forward.responds(to: Self.actionSelector) {
                forward.webView?(webView, decidePolicyFor: navigationAction) { decisionHandler($0, preferences) }
            } else {
                decisionHandler(.allow, preferences)
            }
        }
    }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        prepared(for: navigationAction) { [weak self] in
            guard let forward = self?.forward, forward.responds(to: Self.actionSelector) else { return decisionHandler(.allow) }
            forward.webView?(webView, decidePolicyFor: navigationAction, decisionHandler: decisionHandler)
        }
    }

    private func prepared(for action: WKNavigationAction, then: @escaping () -> Void) {
        guard let url = action.request.url, publisher.isProtected(url) else { return then() }
        publisher.prepareNavigation(to: url, then: then)
    }

    // Every callback this class does not implement itself goes to the inner delegate when it implements it.
    public override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (forward?.responds(to: aSelector) ?? false)
    }
    public override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if super.responds(to: aSelector) { return nil }
        if let forward, forward.responds(to: aSelector) { return forward }
        // WebKit recorded at assignment that the inner delegate implements this callback, and the inner delegate has
        // been released since. Answer as WebKit does without one, rather than crash on an unrecognized selector.
        return NavigationDefaults.shared.responds(to: aSelector) ? NavigationDefaults.shared : nil
    }
}

/// What WebKit does for each `WKNavigationDelegate` callback that a delegate does not implement. The selectors are
/// spelled out, so that callbacks newer than the SDK used to build still match.
private final class NavigationDefaults: NSObject {
    static let shared = NavigationDefaults()
    @objc(webView:decidePolicyForNavigationAction:decisionHandler:)
    func decideAction(_ webView: WKWebView, _ action: WKNavigationAction, _ handler: @escaping (WKNavigationActionPolicy) -> Void) { handler(.allow) }
    @objc(webView:decidePolicyForNavigationAction:preferences:decisionHandler:)
    func decideAction(_ webView: WKWebView, _ action: WKNavigationAction, _ preferences: WKWebpagePreferences,
                      _ handler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) { handler(.allow, preferences) }
    @objc(webView:decidePolicyForNavigationResponse:decisionHandler:)
    func decideResponse(_ webView: WKWebView, _ response: WKNavigationResponse, _ handler: @escaping (WKNavigationResponsePolicy) -> Void) { handler(.allow) }
    @objc(webView:didReceiveAuthenticationChallenge:completionHandler:)
    func challenge(_ webView: WKWebView, _ challenge: URLAuthenticationChallenge,
                   _ handler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) { handler(.performDefaultHandling, nil) }
    @objc(webView:authenticationChallenge:shouldAllowDeprecatedTLS:)
    func deprecatedTLS(_ webView: WKWebView, _ challenge: URLAuthenticationChallenge, _ handler: @escaping (Bool) -> Void) { handler(false) }
    @objc(webView:shouldGoToBackForwardListItem:willUseInstantBack:completionHandler:)
    func backForward(_ webView: WKWebView, _ item: NSObject, _ instant: Bool, _ handler: @escaping (Bool) -> Void) { handler(true) }
    @objc(webView:willSubmitForm:submissionHandler:)
    func submit(_ webView: WKWebView, _ form: NSObject, _ handler: @escaping () -> Void) { handler() }
    // Notifications: nothing to answer.
    @objc(webView:didStartProvisionalNavigation:) func started(_ webView: WKWebView, _ navigation: WKNavigation?) {}
    @objc(webView:didReceiveServerRedirectForProvisionalNavigation:) func redirected(_ webView: WKWebView, _ navigation: WKNavigation?) {}
    @objc(webView:didFailProvisionalNavigation:withError:) func failedEarly(_ webView: WKWebView, _ navigation: WKNavigation?, _ error: Error) {}
    @objc(webView:didCommitNavigation:) func committed(_ webView: WKWebView, _ navigation: WKNavigation?) {}
    @objc(webView:didFinishNavigation:) func finished(_ webView: WKWebView, _ navigation: WKNavigation?) {}
    @objc(webView:didFailNavigation:withError:) func failed(_ webView: WKWebView, _ navigation: WKNavigation?, _ error: Error) {}
    @objc(webViewWebContentProcessDidTerminate:) func terminated(_ webView: WKWebView) {}
    @objc(webView:navigationAction:didBecomeDownload:) func actionDownload(_ webView: WKWebView, _ action: WKNavigationAction, _ download: NSObject) {}
    @objc(webView:navigationResponse:didBecomeDownload:) func responseDownload(_ webView: WKWebView, _ response: WKNavigationResponse, _ download: NSObject) {}
}
