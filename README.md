# Approov WebView Cookie for iOS

[![CI](https://github.com/approov-beta/approov-webview-cookie-ios/actions/workflows/ci.yml/badge.svg)](https://github.com/approov-beta/approov-webview-cookie-ios/actions/workflows/ci.yml)
![iOS 15+](https://img.shields.io/badge/iOS-15%2B-blue)
![Swift Package Manager](https://img.shields.io/badge/SPM-compatible-brightgreen)
![Version 1.0.0](https://img.shields.io/badge/version-1.0.0-blue)
[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)

**Protect the API calls your `WKWebView` makes with [Approov](https://approov.io), without changing a single web page.**

The library keeps an Approov [Custom JWT](https://docs.approov.io/backend-integration/custom-jwts/) in the WebView's cookie store as an `HttpOnly` cookie. The WebView sends it with every request to your protected hosts, like any other cookie. Your backend checks it and rejects requests that do not come from your genuine app.

> Android version: [approov-webview-cookie-android](https://github.com/approov-beta/approov-webview-cookie-android)

## How it works

```mermaid
flowchart LR
    subgraph Device["📱 Your app"]
        Web["WKWebView page<br/>(unchanged)"] -- "fetch, XHR" --> Hook["page script<br/>(added by the library)"]
        Web -- "navigation" --> Nav["navigation delegate"]
        Hook -- "prepare" --> Pub["Cookie publisher<br/>(this library)"]
        Nav -- "prepare" --> Pub
        Pub -- "Custom JWT<br/>when needed" --> SDK["Approov SDK"]
        Pub -- "writes HttpOnly cookie" --> Jar[("WebView<br/>cookie store")]
    end
    Jar -- "request + cookie" --> Edge{"Backend or edge<br/>checks the JWT"}
    Edge -- "valid ✅" --> API["Your API"]
    Edge -. "missing or invalid ❌" .-> Block["Rejected<br/>(401 or 403)"]
```

- **No page changes.** Requests leave exactly as the page built them.
- **Ready before each request.** WKWebView gives the app no call before each request, so the library adds a small script to your pages. It holds each `fetch` and `XMLHttpRequest` to a protected host until the cookie holds a valid JWT. Navigations wait in the navigation delegate. A timer renews the JWT before it expires, so images, scripts and forms always find a valid one.
- **Not readable by page script.** The cookie is `HttpOnly`.

More detail: [How it works](docs/how-it-works.md).

## Which mode do I need?

| Mode | The JWT works | Use it when | Backend check |
| --- | --- | --- | --- |
| **Unbound** | for any request from your genuine app | you want app attestation only | API Shield, or your middleware |
| **Cookie binding** | only with the user's session cookie | the session is in a cookie | + one WAF rule |
| **Header binding** | only with the user's `Authorization` header (or another header) | the session is in a request header | + one WAF rule |

> [!NOTE]
> **What a cookie does not protect against.** The cookie is a bearer credential, like a token in a header. Anything that can read the traffic, such as a TLS-inspecting proxy or a device with a user-installed CA, can copy it and use it until it expires (the account's token lifetime). Binding makes a copied JWT useless with another user's session. It does not stop someone who copied the session too. See the [Security model](docs/security.md).

Binding is explained in [Session binding](docs/session-binding.md).

## Quick start

### 1. Install

Add the package in Xcode (**File > Add Package Dependencies**) or in `Package.swift`:

```swift
.package(url: "https://github.com/approov-beta/approov-webview-cookie-ios", from: "1.0.0")
```

Then add the product **`ApproovWebViewCookieSDK`** to your app target. Requires iOS 15 or later.

### 2. Create a publisher

```swift
import ApproovWebViewCookieSDK

// Once at app start (skip if ApproovURLSession or another service layer already does this).
// A repeat call with the same arguments is ignored.
try ApproovWebViewCookie.initialize(config: "<your-config-string>")

let store = WKWebsiteDataStore.default()        // or .nonPersistent(); one publisher per data store
let publisher = ApproovWebViewCookie.publisher(
    dataStore: store,
    hosts: ["api.example.com", "booking.example.com"],   // hostnames that get the cookie (or host:port)
    binding: nil)                                        // or .cookie("sess"), .header("Authorization", pageOrigins: [...])
```

The hosts are plain hostname strings, not URLs. Every request to one of them gets the cookie.

### 3. Attach your WebView

```swift
let configuration = WKWebViewConfiguration()
configuration.websiteDataStore = store                   // the publisher's data store
let webView = WKWebView(frame: .zero, configuration: configuration)

// Holds each navigation to a protected host until the cookie is ready, then asks your own delegate.
ApproovCookieNavigationDelegate(publisher: publisher, forward: myDelegate).install(on: webView)

// Adds the page script and starts the renewal timer. Call it before the first load.
publisher.attach(to: webView)

try? await publisher.prepare()   // optional: the first image or script request then has the cookie too
webView.load(URLRequest(url: pageURL))
```

**`attach(to:)` and the navigation delegate are required.** Without `attach`, `fetch` and XHR requests do not wait for the cookie and the JWT is not renewed. Without the delegate, a navigation to a protected host can leave before the cookie is ready.

If you keep your own `WKNavigationDelegate`, call the publisher from it instead of using `ApproovCookieNavigationDelegate`:

```swift
func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
             decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
    publisher.decidePolicy(for: action, decisionHandler: decisionHandler)   // prepares, then allows
}
```

> [!WARNING]
> `navigationDelegate` is a weak reference. Do not write `webView.navigationDelegate = ApproovCookieNavigationDelegate(...)`: that object is released at once. `install(on:)` keeps it alive with the WebView. `forward` is weak too: keep `myDelegate` alive yourself.

### 4. Lifecycle

```swift
publisher.detach(from: webView)   // when you are done with the WebView: stops the timer once no WebView is left
await publisher.clear()           // logout or account switch: deletes the JWT and its cookies
```

With session binding you do not need `clear()`: the publisher follows the session. A WebView released without `detach` is noticed when the next timer fires. Nothing else is needed on background or foreground.

### 5. When attestation fails

A device that fails attestation gets no Custom JWT, so its requests go out without the cookie and your backend rejects them. To show your own page instead of your backend's error, set `configuration.onStatus`. See [When attestation fails](docs/how-it-works.md#when-attestation-fails).

### 6. Set up your backend

1. Enable Custom JWTs on your Approov account and give them a key set of their own.
2. Make your backend (or Cloudflare API Shield) read the JWT from the `__Host-Approov-Token` cookie and reject requests without a valid one.
3. For binding, add the WAF rule for your mode.

Step by step: [Backend setup](docs/backend-setup.md).

### 7. Check it works

Load a page that calls your API. The request should carry the `__Host-Approov-Token` cookie and your backend should accept it. If it does not, see [Troubleshooting](docs/troubleshooting.md).

## Documentation

| Guide | What you will find |
| --- | --- |
| [How it works](docs/how-it-works.md) | The page script, the timer, renewal and failures |
| [Session binding](docs/session-binding.md) | Binding the JWT to a session cookie or a request header |
| [Backend setup](docs/backend-setup.md) | Approov account, API Shield, the WAF rules, or your own middleware |
| [Configuration](docs/configuration.md) | Every option, with defaults |
| [Security model](docs/security.md) | What each mode protects against, and what it does not |
| [Compatibility](docs/compatibility.md) | Supported iOS and SDK versions |
| [Troubleshooting](docs/troubleshooting.md) | Common problems and how to fix them |
| [Migrating from the bridge](docs/migration.md) | Moving from `approov-service-ios-webview` |
| [Testing](Testing/README.md) | Unit tests and the WebView test harness |
| [Test evidence](docs/evidence.md) | What has been verified, on which versions |

## Repository layout

```text
Sources/      the library: the publisher and its page script, and the Approov SDK layer
cloudflare/   the WAF rules for cookie and header binding
docs/         guides
Testing/      unit tests, the harness app, test backend, WAF check and results
```

## Status

Version **1.0.0**. See the [changelog](CHANGELOG.md). What has not been verified yet, such as runs on physical devices, is listed in [Test evidence](docs/evidence.md#not-yet-verified). Report problems as [GitHub issues](https://github.com/approov-beta/approov-webview-cookie-ios/issues).

## Contributing and security

See [CONTRIBUTING.md](CONTRIBUTING.md). Please report vulnerabilities privately as described in [SECURITY.md](SECURITY.md).

## License

MIT, see [LICENSE](LICENSE).
