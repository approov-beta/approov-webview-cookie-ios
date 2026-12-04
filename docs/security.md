# Security model

[← Back to README](../README.md)

## What each mode protects against

| Attack | Unbound | Cookie or header binding |
| --- | :-: | :-: |
| A request that does not come from the genuine app | ✅ blocked | ✅ blocked |
| Page JavaScript (XSS) reads the JWT | ✅ blocked (`HttpOnly`) | ✅ blocked |
| JWT copied off the wire, used on the native API | ✅ blocked (own key set) | ✅ blocked |
| JWT copied off the wire, used with the attacker's own session | ❌ works until `exp` | ✅ blocked |
| JWT copied, used with no session at all | ❌ works until `exp` | ❌ works until `exp`, as an anonymous request |
| JWT and session copied together, replayed until `exp` | ❌ works | ❌ works |
| Script running in an allowed page issues requests | ❌ works | ❌ works |

## The contract

- **The cookie is a bearer credential** shared by every request to the host. Anyone who copies it can use it until it expires (the account's token lifetime), exactly as for a token sent in a header.
- **The backend is the only enforcement point.** It, or Cloudflare API Shield with the cookie as token source, must reject missing, expired and invalid JWTs on every protected route.
- **`HttpOnly` stops page script from reading the JWT, not from using it.** XSS on a trusted page can still issue requests. Keep normal web security and authorization.
- **The JWT is signed with its own key set**, so a JWT taken from the WebView is rejected by the native API. This needs the `approov keyset` steps in [Backend setup](backend-setup.md#1-approov-account).
- **Binding narrows reuse** of a copied JWT to the session it was issued for. It does not stop someone who can read the connection and so holds the session too, and it does not cover requests made before a session exists, such as the login request itself.
- **Header binding trusts the page script for the header value.** Only pages served from the `pageOrigins` you list can bind, over HTTPS. Script running in such a page can bind the JWT to a value of its choice, but it can already send requests with the app's JWT anyway.
- **A rejected device knows it was rejected.** A Custom JWT fetch tells the device that attestation failed. An Approov token fetch does not. Show a generic message. The page script from the status carries only the status name: keep the ARC and rejection reasons in your support logs.
- **No TLS pinning, no secret insertion, no request signing.** Keep pinning and secrets on native transports.
- **`SameSite=Strict` by default.** The cookie is never sent from cross-site contexts.

## Reporting a vulnerability

See [SECURITY.md](../SECURITY.md).
