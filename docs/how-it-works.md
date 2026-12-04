# How it works

[← Back to README](../README.md)

## The cookie

The publisher writes the same Custom JWT to every protected host:

```http
Set-Cookie: __Host-Approov-Token=<Custom JWT>; Secure; HttpOnly; Path=/; SameSite=Strict; Max-Age=<seconds until the JWT expires>
```

| Attribute | Why |
| --- | --- |
| `__Host-` prefix | The browser refuses overwrites from sibling hosts or insecure pages, and fixes `Path=/`. |
| `Secure` | Sent over HTTPS only. |
| `HttpOnly` | Page JavaScript cannot read the JWT. |
| `SameSite=Strict` | Never sent from cross-site contexts. |
| `Max-Age` | Ends when the JWT expires, so an expired JWT is never sent. |

The WebView owns every request and response. The library only makes sure the right cookie is in the store before the WebView sends a request to a protected host.

## When the publisher prepares the cookie

Android's WebView calls the app before every request. WKWebView does not, so the publisher prepares the cookie at these moments:

| Moment | How | Covers |
| --- | --- | --- |
| Before each `fetch` and asynchronous `XMLHttpRequest` to a protected host | A script the publisher adds to every page and frame of an attached WebView holds the request until the publisher answers | The page's API calls |
| Before each navigation to a protected host | `ApproovCookieNavigationDelegate`, or `decidePolicy` from your own delegate | Documents and frames |
| When the JWT is due for renewal | A timer, while a WebView is attached | Images, scripts, forms, beacons, WebSockets and anything else the script does not hold |
| With cookie binding, when the session cookie changes | WebKit's cookie-store observer, or polling where the observer is silent | The same, right after a login or logout |
| When the app comes back to the foreground | A notification | Timers do not run while the app is suspended |

## A request, step by step

```mermaid
sequenceDiagram
    autonumber
    participant Page as Web page
    participant Script as Page script<br/>(added by the publisher)
    participant Pub as Cookie publisher
    participant SDK as Approov SDK
    participant Jar as Cookie store
    participant API as Protected API

    Page->>Script: fetch("https://api.example.com/x")
    Script->>Pub: prepare (URL, and the header suffix with header binding)
    alt no JWT, JWT near expiry, or the session changed
        Pub->>SDK: fetch a Custom JWT (an attestation)
        SDK-->>Pub: Custom JWT
        Pub->>Jar: write __Host-Approov-Token for every protected host
    else cookie missing from the store
        Pub->>Jar: write it again
    end
    Pub-->>Script: ready
    Script->>API: the page's request, unchanged (the WebView adds the cookie)
    API-->>Page: response
```

The request goes out whatever the publisher answers, and after 15 s at most. The backend decides.

With header binding the reply also carries a hold, which the script returns when the response arrives. Until then the publisher does not switch the cookie to another header value. See [Two values at once](session-binding.md#two-values-at-once).

## What the publisher does for each preparation

1. Works out the binding: none, a suffix of the session cookie, or the suffix of the request header the script sent. See [Session binding](session-binding.md).
2. Fetches a new Custom JWT when there is none, when the binding changed, or when less than a quarter of the JWT's lifetime is left (at least 2 s, at most 30 s). The request waits for it, as a native API call waits for its Approov token.
3. Writes the cookie to every protected host after a fetch, or where it is missing (the app may have cleared the store).

Preparations run one at a time. When a burst of requests arrives together, the first one fetches and the others find the JWT ready.

There is one JWT for all protected hosts. The SDK does not cache Custom JWTs, and every fetch is an attestation, so the publisher keeps the JWT for its lifetime.

## The JWT's lifetime

Approov Custom JWTs carry `iat` and `exp`. The publisher counts the lifetime, `exp - iat`, from the moment it asked for the JWT, on a clock that does not jump when the user sets the device clock. A device clock that is minutes ahead of or behind the issuer therefore does not shorten or stretch the cookie. Without `iat`, `exp` is compared with the device clock.

## When a fetch fails

| Failure | What happens |
| --- | --- |
| No network, poor network, Approov service unreachable, or MITM detected | A JWT that is still valid for more than a second is kept. |
| Rejected attestation, any other failure, or a JWT that is already expiring when it arrives | The JWT and its cookies are deleted. |
| Repeated failures | No new fetch for the same binding for 2 s, then 4 s, doubling up to 30 s. Requests in that window go out without a JWT. A new session or header value is tried at once. While a WebView is attached, the timer tries again when the wait ends. |

Without that wait, a device that fails attestation would attest again for every request.

## When attestation fails

A Custom JWT is not like an Approov token here. When a device fails attestation, an Approov token fetch still returns a token, and only your backend can tell that it is invalid. A Custom JWT fetch returns `REJECTED` and no JWT. So:

- **Requests go out without the cookie.** Your backend answers them as it answers any request without a valid JWT, for example with `401`. The page cannot tell this from an expired session or a network problem.
- **Navigations still load.** A navigation to a protected host shows whatever your backend returns for a request without the cookie.
- **The device knows.** The result is visible on the device, not only on your server. Show a generic message. Keep the ARC and the rejection reasons out of the page.
- **The publisher keeps trying**, 2 s to 30 s apart, and writes the cookie again when an attestation passes. Requests in that wait attest nothing: they go out without the cookie and are not reported again.

Set `onStatus` to act on it. The publisher calls it on the main thread after each attestation that leaves no valid JWT, and with `active` when a JWT is in the cookie again. A renewal that passes is not reported. Each failed attestation has its own ARC, so a device that keeps failing gets a call every 2 s to 30 s: make what you do with `rejected` safe to repeat.

| `status.kind` | Meaning |
| --- | --- |
| `.active` | A valid JWT is in the cookie. |
| `.unavailable` | The Approov service cannot be reached and no valid JWT is left. `sdkStatus` says why: `NO_NETWORK`, `POOR_NETWORK`, `NO_APPROOV_SERVICE` or `MITM_DETECTED`. |
| `.rejected` | Attestation failed (`sdkStatus` `REJECTED`). `arc` and `rejectionReasons` are this attestation's, empty unless rejection reasons are enabled for the account. |
| `.failed` | Anything else, usually in the integration. `sdkStatus` names the SDK status, such as `DISABLED` (Custom JWTs not enabled) or `BAD_PAYLOAD`. It is empty when the failure did not come from the SDK, such as a device clock far ahead. |

Show your own native screen, or tell the page. `status.pageScript` is JavaScript that sets `window.approovStatus` and fires an `approov:status` event. It carries only the status name. The publisher never runs it. Run it with each status, and again when a page finishes loading, so that a page loaded later knows too:

```swift
var lastStatus: ApproovCookieStatus?

configuration.onStatus = { [weak self] status in
    if status.kind == .rejected { supportLog("Approov rejected: \(status.arc) \(status.rejectionReasons)") }
    self?.lastStatus = status
    self?.webView?.evaluateJavaScript(status.pageScript)
}

// In your navigation delegate (ApproovCookieNavigationDelegate forwards it)
func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    if let lastStatus { webView.evaluateJavaScript(lastStatus.pageScript) }
}
```

In the page:

```js
const onApproovStatus = (status) => { if (status === 'rejected') showDeviceCheckFailed(); };
window.addEventListener('approov:status', (event) => onApproovStatus(event.detail.status));
if (window.approovStatus) onApproovStatus(window.approovStatus);
```

Before the first load you can also decide natively: on a rejected device, `try await publisher.prepare()` throws `ApproovCookieError.attestationRejected`.

On a simulator, attestation fails unless the app passes a development key (`initialize(config:developmentKey:)`). The harness mode `mockRejected` runs this whole sequence: two rejected attestations, the page told, then active again.

## What the script does not hold

| Request | What happens |
| --- | --- |
| **Images, scripts, forms, beacons, WebSockets** | They carry the cookie in the store. The timer renews the JWT before it expires, so they find a valid one. Right after a login they can carry the JWT of the previous session for up to a second (cookie binding). |
| **Synchronous `XMLHttpRequest`** | It cannot wait. It carries the cookie in the store. |
| **Web Workers and service workers** | The script runs in pages and frames only. A worker's `fetch` carries the cookie in the store. |

The script replaces `window.fetch` and `XMLHttpRequest.prototype.open`, `setRequestHeader`, `send` and `abort` with wrappers that call the originals. If the page calls `abort()` or `open()` while a request waits for the publisher, the request is dropped and the page gets `abort` and `loadend`. A `keepalive` fetch, often sent while the page unloads, does not wait: it goes out with the cookie in the store.

A navigation waits for the publisher 15 s at most, as a request does. After that it goes ahead, and the preparation finishes in the background.

## Next

- Bind the JWT to the user's session: [Session binding](session-binding.md)
- Set up the backend: [Backend setup](backend-setup.md)
