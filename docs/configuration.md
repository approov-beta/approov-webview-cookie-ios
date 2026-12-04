# Configuration

[← Back to README](../README.md)

## Creating a publisher

```swift
// Hosts and binding only
let publisher = ApproovWebViewCookie.publisher(dataStore: store, hosts: ["api.example.com"], binding: nil)

// Every option
var configuration = ApproovCookieConfiguration(protectedHosts: ["api.example.com"],
                                               binding: .header("Authorization", pageOrigins: ["https://shop.example.com"]))
configuration.sameSite = .none
configuration.log = { print("[approov-cookie]", $0) }
let publisher = ApproovWebViewCookie.publisher(dataStore: store, configuration: configuration)
```

The publisher copies and checks the configuration when it is created. A configuration that cannot work (no hosts, a URL instead of a host, header binding without HTTPS page origins) stops with a precondition failure. Use **one publisher per data store**, and give a new publisher WebViews with a new `WKWebViewConfiguration`: attaching a WebView whose configuration another publisher already uses stops with a precondition failure.

## Options

| Field | Default | Notes |
| --- | --- | --- |
| `protectedHosts` | required | Hostnames, or `host:port`, such as `"api.example.com"`. Not URLs. Only HTTPS requests to them get the cookie. Cookies are not port-scoped, so the cookie is written per hostname. |
| `binding` | `nil` | `.cookie(name)`, `.header(name, pageOrigins:)`, or `nil` for an unbound JWT. See [Session binding](session-binding.md). |
| `cookieName` | `__Host-Approov-Token` | The `__Host-` prefix makes the browser refuse sibling-host or insecure overwrites. Must be a valid cookie name. |
| `sameSite` | `.strict` | `.strict`, `.lax` or `.none`, for every protected host. Use `.none` for `file://` or custom-scheme pages that are not same-site with the API. |
| `bindingSuffixLength` | 20 | Characters of the session value in the `bind` claim. Never more than half the value, never fewer than 8. |
| `sessionPollInterval` | 1 s | Cookie binding: how often the session cookie is read where WebKit's cookie-store observer is silent (at least 0.25 s). Unused while the observer works. |
| `claims` | `[:]` | Extra Custom JWT claims, for example an audience. `bind` is the publisher's. |
| `fallbackTokenLifetime` | 300 s | Used only when the JWT's `exp` cannot be read (an encrypted JWT). Must be positive and must not exceed the account's token lifetime. |
| `log` | `nil` | Receives a line for each failed attestation, for each renewal that failed while the current JWT was kept, and once if the cookie-store observer is silent. |
| `onStatus` | `nil` | Called on the main thread after each attestation that leaves no valid JWT, and with `active` when one is in the cookie again. See [When attestation fails](how-it-works.md#when-attestation-fails). |

## Calls

| When | Call |
| --- | --- |
| After creating the WebView, before the first load | `publisher.attach(to: webView)` **Required.** Adds the page script and starts the renewal timer. |
| Navigation delegate | `ApproovCookieNavigationDelegate(publisher:forward:).install(on: webView)`, or `publisher.decidePolicy(for:decisionHandler:)` from your own delegate. **Required.** |
| Before the first load, optional | `try await publisher.prepare()`, so the first image or script request carries the cookie too. Call it after `attach`: until a WebView uses the data store, WebKit's cookie store can take tens of seconds to answer. |
| When you are done with the WebView | `publisher.detach(from: webView)`. With no attached WebView left, the timers and the cookie observer stop. A WebView released without this call is noticed when the next timer fires. |
| Logout or account switch | `await publisher.clear()`. With session binding it is not needed. |

There is nothing to call on background or foreground.

## Navigation delegate

`ApproovCookieNavigationDelegate` prepares the cookie before every navigation to a protected host, then forwards every `WKNavigationDelegate` callback your own delegate implements (both `decidePolicyFor navigationAction` variants, `decidePolicyFor navigationResponse`, `didReceive challenge`, `webViewWebContentProcessDidTerminate` and so on). Callbacks your delegate does not implement are reported as unimplemented, so WebKit keeps its defaults.

`install(on:)` assigns the delegate and keeps it alive for as long as the WebView lives. `WKWebView.navigationDelegate` is a weak reference, so a delegate that is only assigned to it is released at once. If your own delegate is released before the WebView, the callbacks it implemented get WebKit's default answers.

> [!IMPORTANT]
> Set `forward` **before** the delegate goes onto the WebView. WebKit records the implemented callbacks at assignment. `forward` is a weak reference: your own delegate must be kept alive by your code.

## Things to know

- **If the app clears the cookie store** (for example `WKWebsiteDataStore.removeData` at logout), the JWT cookie goes with it. The next preparation writes it again.
- **The page script** replaces `window.fetch` and `XMLHttpRequest` methods with wrappers. Bot-management scripts that fingerprint patched natives can see this. If your pages sit behind one (Cloudflare challenges, Turnstile), test them in the WebView.
- **Custom JWT fetches are attestations.** The publisher fetches one at first use, when the binding changes, and shortly before the JWT expires. Nothing else triggers a fetch.

## Initializing the SDK

`ApproovWebViewCookie.initialize` may be called again with the same arguments, for example each time the WebView screen opens. It throws if the SDK was already initialized with a different config, update config or comment. That happens when another layer (a service layer, a plugin) initializes Approov with its own arguments: let one place in the app do it.
