# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [1.0.0] - 2026-12-04

First release. Keeps an Approov Custom JWT in the `WKWebView` cookie store, so ordinary browser requests to protected hosts carry app attestation without page changes.

### Added

- `ApproovCookiePublisher` writes the JWT as a `__Host-Approov-Token` cookie (`Secure`, `HttpOnly`, `SameSite=Strict` by default) that expires with the JWT.
- `attach(to:)` adds a small script to the WebView's pages. It holds each `fetch` and asynchronous `XMLHttpRequest` to a protected host until the cookie holds a valid JWT. `ApproovCookieNavigationDelegate`, or `decidePolicy(for:decisionHandler:)` from your own delegate, does the same for navigations. While a WebView is attached, a timer renews the JWT before it expires, so images, scripts and forms always find a valid one.
- One Custom JWT for all protected hosts. A new one is fetched at first use, when the binding changes, and when less than a quarter of its lifetime is left (2 to 30 s). Optional `prepare()` fetches the first one before the page loads.
- Cookie binding (`.cookie(name)`): a suffix of the session cookie (8 to 20 characters, never more than half the value) goes in the `bind` claim. The publisher follows the session cookie, so a login, session change or logout needs no call. Where WebKit's cookie-store observer is silent (non-persistent stores on iOS 18.6 and 26.2), it polls the session cookie every second.
- Header binding (`.header(name, pageOrigins:)`, such as `Authorization`): the page script reads the header from `fetch` and asynchronous XHR and sends the publisher only its suffix, by the same rule. A new header value waits until the requests prepared for the previous value have their response, at most 5 s, so a token refresh drops no request.
- The JWT's lifetime is `exp - iat` from the start of the fetch, on a clock that the device time does not move.
- After a failed fetch, the provider is not asked again for the same binding for 2 s, doubling up to 30 s. Network failures and "MITM detected" keep a JWT that is still valid.
- `onStatus` and `ApproovCookieStatus` (`active`, `unavailable`, `rejected`, `failed`, with the SDK status, the ARC and the rejection reasons): a call on the main thread after each attestation that leaves no valid JWT, and with `active` when a JWT is in the cookie again, so an app can show its own page on a device that fails attestation. `pageScript` tells a page the status through `window.approovStatus` and an `approov:status` event. The publisher never runs it.
- A failed attestation is logged once. Requests in the wait after it attest nothing and log nothing.
- `ApproovWebViewCookie.publisher(dataStore:hosts:binding:)` and `publisher(dataStore:configuration:)` create publishers backed by the Approov SDK. `initialize(config:developmentKey:)` ignores a repeat call with the same arguments.
- `ApproovCookieNavigationDelegate.install(on:)` keeps the delegate alive with the WebView, and the delegate forwards every callback your own delegate implements.
- `cloudflare/waf-binding-rule.txt` and `cloudflare/waf-binding-rule-header.txt`: Cloudflare WAF rules for cookie and header binding, identical to the Android repository. On a live zone the cookie rule passed 30 of 30 cases and the header rule 19 of 19.
- `Testing/`: unit tests, a WebView test harness (app, enforcing backend, runner), the live WAF check and recorded results for iOS 18.6, 26.2 and 27.0.

### Security

- The WAF rules reject duplicated token, session cookie and header values, and `bind` claims shorter than 8 characters or longer than half the session value. They match the protected path in lower case and block requests whose headers Cloudflare truncated.
- The header rule rejects a value that is not exactly one scheme and one token, so trailing text or a second value cannot carry a stolen `bind` claim past it.
- Header binding is taken only from pages of the HTTPS origins you list. The publisher checks the origin of the frame that asks, so another page in the WebView cannot bind the JWT to a value of its choice.

[Unreleased]: https://github.com/approov-beta/approov-webview-cookie-ios/compare/1.0.0...main
[1.0.0]: https://github.com/approov-beta/approov-webview-cookie-ios/releases/tag/1.0.0
