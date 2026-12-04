# Compatibility

[← Back to README](../README.md)

| | Minimum | Why | Verified on |
| --- | --- | --- | --- |
| **iOS** | **15.0** | `WKScriptMessageHandlerWithReply` (iOS 14) is the newest API used. Xcode 27 cannot build for anything below 15.0, and `Package.swift` pins the package there. The compiler enforces API availability against that floor. | Harness runs on iOS 18.6, 26.2 and 27.0 simulators (the oldest and newest runtimes Xcode 27 can install). |
| **Approov SDK** | **3.5.3** | `ApproovWebViewCookieSDK` depends on the SDK package, which has `fetchCustomJWTAndWait`. | Real-SDK runs, see [Test evidence](evidence.md). |
| **WebKit features** | `__Host-` prefix, `SameSite=None`, `HttpOnly` through `WKHTTPCookieStore` | All available since iOS 13. | Measured on all runtimes above. |

## Device clock

The publisher counts a Custom JWT's lifetime as `exp - iat` from the moment it asked for it, on a clock that keeps running while the device sleeps and does not jump when the user sets the time. A device clock that is ahead of or behind the issuer therefore does not change how long the cookie lives. Approov Custom JWTs carry `iat`. A JWT without `iat` is compared with the device clock, and one that looks expired on arrival counts as a failed fetch.

The cookie's `Max-Age` is turned into an expiry time by WebKit with the device clock. If the user sets the clock forward after the cookie was written, WebKit drops the cookie early, and the next preparation (a request through the page script, a navigation or the timer) writes it again.

Not yet measured: a real device with a wrong clock against the real SDK. The unit tests cover 400 s either way.

## Other notes

- **Pages written for old browsers** work: the page script uses `fetch`, `Headers`, `URL`, `WeakMap` and arrow functions, which every supported WKWebView has.
- **`file://` and custom-scheme pages** need `sameSite = .none`: the cookie is not sent from a page that is not same-site with the API.
