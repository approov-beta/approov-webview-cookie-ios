# Migrating from the transport bridge

[← Back to README](../README.md)

Moving from `approov-service-ios-webview` to the cookie approach.

## Steps

1. **Remove the bridge** installation and its `protectedEndpoints` and `allowedOrigins` configuration. The page keeps using ordinary `fetch` and XHR.
2. **Add the publisher**: create it, attach the WebView and install the navigation delegate. See the [Quick start](../README.md#quick-start).
3. **Set up Custom JWTs** on the Approov account, and make the backend read the JWT from the cookie. Native traffic keeps sending its normal Approov token in a header. See [Backend setup](backend-setup.md).

## What changes

| Bridge feature | Cookie approach |
| --- | --- |
| Approov token on WebView requests | A Custom JWT in an `HttpOnly` cookie, signed with its own key, so it does not work on the native API |
| Token binding to a request header | [Header binding](session-binding.md#header-binding): the JWT is bound to the header the page sends, such as `Authorization` |
| Native secret substitution | ❌ Not available |
| Message signing | ❌ Not available in 1.0 |
| Pinning of the bridged connection | ❌ Not available. The WebView's own TLS trust applies, so traffic through an intercepting corporate proxy, which the bridge refused, now goes through. |
| `excludedPathPrefixes` | Not needed. Protecting a document host is harmless: the cookie just rides along. |

## Differences to expect

- **Cross-site navigations.** `SameSite=Strict` is not sent on a top-level navigation arriving from a cross-site page (an identity or payment provider on another site). Keep the document hosts out of the protected hosts and protect only the API hosts. `sameSite` applies to every protected host.
- **Cookie path.** The `__Host-` prefix fixes `Path=/`.
- **First document request.** It carries the cookie: the navigation delegate prepares it.
- **Bot management.** The page script wraps `fetch` and `XMLHttpRequest`, as the bridge did. Test pages that sit behind bot management.
