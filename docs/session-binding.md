# Session binding

[← Back to README](../README.md)

Without binding, a JWT copied from the cookie works for any request until it expires. With binding, it works only together with the user's session: the session cookie, or a request header such as `Authorization`.

| | How |
| --- | --- |
| **The JWT only works with one user's session** | A suffix of the session value goes in the JWT's `bind` claim. The backend accepts the JWT only with a session value that ends with it. |
| **The JWT only works in the WebView** | Custom JWTs are signed with a key set of their own, so the native API rejects them. See [Backend setup](backend-setup.md#1-approov-account). |
| **The native app keeps its own binding** | The `bind` claim is separate from `pay`, which native token binding uses. |
| **The session value stays private** | The suffix is never more than half the value, so the full session value is never sent to Approov. |

The rule is the same as on Android, and the backend checks it with the same WAF rules.

## Pick a binding source

```mermaid
flowchart LR
    Q{"Where does the API<br/>find the user's session?"}
    Q -- "Session cookie" --> C["<b>Cookie binding</b><br/>.cookie(&quot;sess&quot;)<br/>bind = suffix of the cookie value"]
    Q -- "Request header" --> H["<b>Header binding</b><br/>.header(&quot;Authorization&quot;, pageOrigins: …)<br/>bind = suffix of the header value"]
    C --> W["Checked by:<br/>waf-binding-rule.txt"]
    H --> W2["Checked by:<br/>waf-binding-rule-header.txt"]
```

Both are set with the `binding` argument of `ApproovWebViewCookie.publisher`. The rest of the [Quick start](../README.md#quick-start) stays the same.

## Cookie binding

```swift
let publisher = ApproovWebViewCookie.publisher(dataStore: store, hosts: ["api.example.com"], binding: .cookie("sess"))
```

The publisher reads the session cookie from the WebView's cookie store (including `HttpOnly` cookies) and puts **the last 20 characters** of its value in the `bind` claim.

```mermaid
sequenceDiagram
    autonumber
    participant Page as Web page
    participant Pub as Cookie publisher
    participant Approov as Approov service
    participant API as Backend

    Page->>API: POST /login
    API-->>Page: Set-Cookie: sess=…a8f3e2c1d9b7…
    Page->>Pub: next fetch → page script
    Note over Pub: session cookie changed
    Pub->>Approov: Custom JWT with bind = last 20 characters of sess
    Approov-->>Pub: signed Custom JWT
    Pub->>Pub: cookie written before this request leaves
    Pub-->>API: GET /api/orders (sess + JWT cookie)
    API->>API: does sess end with bind? ✅
```

Each preparation reads the session cookie. When it appears, changes or goes away (login, refresh, logout), a new JWT is fetched and written before the request that is waiting goes out. No call is needed at login or logout.

If the session cookie changes while the JWT is being fetched or written (a login response arriving at that moment), the publisher fetches again for the new value. After three changes in a row it gives up and leaves no cookie, rather than a wrong one.

### Requests the script does not hold

Images, scripts, forms and beacons do not wait for the publisher. For them the publisher watches the cookie store through WebKit's cookie-store observer. Where that observer stays silent, it reads the session cookie every `sessionPollInterval` (1 s). It finds out which applies by itself: its own cookie write must come back as an observer event within a second.

| Data store | Observer works? (measured) |
| --- | --- |
| Non-persistent, iOS 18.6 and 26.2 | No, polling is used |
| Non-persistent, iOS 27.0 | Yes |
| Default (persistent) | Yes |

Until the new JWT is written, such a request carries the JWT of the previous session, and the backend rejects it. Measured after a login followed only by images: 0.15 to 0.31 s with the observer and 0.92 s with polling (mock attestations of 150 ms), 0.61 s with the real SDK on either path ([Test evidence](evidence.md)).

### Rules for your session cookie

| Rule | Why |
| --- | --- |
| Use session values of **32 characters or more** | The `bind` value is at most half the session value and at least 8 characters. A shorter, missing or duplicated cookie gives no binding, and the backend rejects the request. |
| Set it with **`Path=/`** and a domain that covers every protected host | There is one JWT for all hosts, so every protected host must see the same session cookie. |
| Keep the value **stable for the session** | Every change costs an attestation. |

## Header binding

Use this when the API finds the session in a request header, such as `Authorization: Bearer …`.

```swift
let publisher = ApproovWebViewCookie.publisher(
    dataStore: store,
    hosts: ["api.example.com"],
    binding: .header("Authorization", pageOrigins: ["https://shop.example.com"]))   // the origins of your pages, HTTPS
```

WKWebView does not show the app a request's headers. The publisher's page script reads the named header from each `fetch` and asynchronous `XMLHttpRequest` to a protected host, and sends the publisher the last 20 characters of its value, including any `Bearer ` prefix. The full header value never leaves the page. The publisher puts that suffix in the `bind` claim.

The suffix follows the same rule as on Android and in the WAF rule: at most half the value, at least 8 characters. Leading and trailing whitespace is removed first, as the browser removes it. An empty value, or two values joined with a comma (a header set twice), gives no suffix.

| Request | JWT it gets |
| --- | --- |
| `fetch` or async XHR with the header | A JWT bound to that value. The same value again reuses it. |
| Without the header (a navigation, an image, a call before login) | The current JWT, whatever it is bound to. Before the first header, an unbound one. |
| With a value that cannot be bound (shorter than 16 characters, or two values joined with a comma) | The current JWT. The WAF rule blocks the request: it refuses a value that is not exactly one scheme and one token, and a value the JWT is not bound to. |
| Synchronous XHR, a worker's `fetch` | The current JWT: the script cannot hold them or read their headers. |

Only pages served from `pageOrigins` can bind. The script does not run on other pages, and the publisher refuses a binding from any other frame. Otherwise a page loaded from elsewhere could bind the JWT to a value of its choice. Creating a publisher with header binding and no HTTPS page origins stops with a precondition failure.

### Two values at once

There is one cookie per host, so it can be bound to one header value at a time. On iOS a prepared request leaves only after the page script has heard back from the publisher, and a cross-origin one only after its preflight. If the cookie switched to another value in that time, the request would go out with a JWT bound to the wrong value.

So a request with a new value waits until the requests the publisher prepared for the previous value have their response headers, at most 5 s. The page script tells the publisher when they arrive. Requests with the same value never wait for each other.

The harness measured this with 150 ms attestations on iOS 18.6, 26.2 and 27.0 (`mockHeaderRace`, [Test evidence](evidence.md)):

| Scenario | Failed requests | JWT fetches |
| --- | --- | --- |
| Token rotation: 10 requests with the old value in flight, then 10 with the new one | 0 | 1 |
| The same across origins, every request preflighted | 0 | 1 |
| 20 requests alternating between two values | 0 | 2 to 4 |
| 10 requests alternating, one at a time | 0 | 9 |

Without the wait, 3 of 20 requests failed in the rotation and 5 of 20 across origins. A token refresh is safe. A page that uses two credentials on the same hosts at the same time waits and attests on almost every switch: use one credential per WebView for the protected hosts.

A long poll holds the old value until its response headers arrive, so a new value can wait up to 5 s behind it. While it waits, other preparations wait too.

## Renewal and failures

| Situation | Behaviour |
| --- | --- |
| JWT nearing expiry | Renewed when less than a quarter of its lifetime is left (2 s to 30 s), by the next request or by the timer, with the same binding. |
| Temporary failure (no network, poor network, Approov service unreachable, MITM detected) | A JWT that is still valid for more than a second is kept. |
| Rejected attestation, any other failure, or a JWT already expiring on arrival | The JWT and its cookies are deleted. |
| Repeated failures | No new fetch for the same binding for 2 s, then 4 s, doubling up to 30 s. Requests in that window go out without a JWT. A new session or header value is tried at once. |

## Effect on native API calls

Every Custom JWT fetch is a full attestation. The SDK clears its cached Approov tokens first, and the same attestation brings new ones, so native calls through an Approov service layer go on without attesting again. If the fetch fails, the native tokens are gone too, and the next native call attests again. (Read from the SDK source and seen in a real-SDK run on iOS.)

## Next

- [Backend setup](backend-setup.md) for the WAF rules
- [Security model](security.md) for what binding does and does not stop
