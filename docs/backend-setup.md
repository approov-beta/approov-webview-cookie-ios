# Backend setup

[← Back to README](../README.md)

The library puts the JWT in the cookie. **Your backend is the only enforcement point**: it must reject missing, expired and invalid JWTs on every protected route.

This guide is the same for iOS and Android. The files in [`cloudflare/`](../cloudflare) are identical in both repositories.

## What do I need?

| Mode | 1. Approov account | 2. JWT check | 3. Binding rule |
| --- | :-: | :-: | :-: |
| Unbound | ✅ | ✅ | |
| Cookie binding | ✅ | ✅ | [`waf-binding-rule.txt`](../cloudflare/waf-binding-rule.txt) |
| Header binding | ✅ | ✅ | [`waf-binding-rule-header.txt`](../cloudflare/waf-binding-rule-header.txt) |

No Worker is needed for any mode.

## 1. Approov account

Run once, with the `admin` role. These settings apply to the whole account.

```sh
approov customjwt -setEnabled
approov keyset -kid webview -add ES256
approov customjwt -keySetKID webview
approov keyset -getJWKS jwks.json
```

> [!CAUTION]
> The dedicated key set is required. Without it, a Custom JWT is signed with the account secret (the same key as normal Approov tokens), and a JWT taken from the WebView would be accepted by your native API.

`jwks.json` holds the public key your edge uses to verify the Custom JWTs. You do not need to register the WebView's hosts as Approov API domains: Custom JWTs are not tied to a domain.

## 2. Check the JWT

**Cloudflare:** create an [API Shield JWT validation](https://developers.cloudflare.com/api-shield/security/jwt-validation/) token configuration that:

- reads the token from the cookie `__Host-Approov-Token`, and
- holds the public key from `jwks.json`.

Then block requests to the protected paths without a valid token. For unbound mode that is all. For binding, the WAF rule in step 3 does the blocking, so you do not need a separate rule.

**Your own middleware:** verify the JWT from the `__Host-Approov-Token` cookie with the public key from `jwks.json`: the ES256 signature, `kid` and `exp`. Require exactly one token cookie. Approov Custom JWTs carry no `iss` claim; check an issuer or audience only if you add one through the publisher's `claims` option.

## 3. Binding rule

### Cookie binding

```mermaid
flowchart LR
    R["Request"] --> S["API Shield<br/>validates the JWT<br/>from the cookie"]
    S --> W{"WAF rule<br/>(Block)"}
    W -- "bind claim matches<br/>the session cookie" --> O["Origin ✅"]
    W -- "no valid token,<br/>duplicate cookies,<br/>or bind mismatch" --> B["Blocked ❌"]
```

1. Create a **WAF custom rule** with the **Block** action, using [`cloudflare/waf-binding-rule.txt`](../cloudflare/waf-binding-rule.txt).
2. Replace the placeholders:

| Placeholder | Replace with |
| --- | --- |
| `<CFG>` | Your API Shield token configuration ID |
| `api.example.com`, `/api` | Your protected host and path, in lower case |
| `https://app.example.com` | The page origin whose CORS preflights are let through, and its methods |
| `sess` | Your session cookie name |
| `__Host-Approov-Token` | Your token cookie name, if you changed it |

The rule matches the protected path in lower case, because many origins route `/API/orders` like `/api/orders`. It blocks a request to the protected paths (other than a permitted CORS preflight) when:

1. Cloudflare dropped headers because the request had too many (`http.request.headers.truncated`), or
2. there is no valid token, or
3. the token cookie appears more than once, or
4. the session cookie appears more than once, or
5. a non-empty session cookie is present and the token's `bind` claim is missing, shorter than 8 characters, longer than half the session value, or not what the session cookie ends with.

A request without a session cookie passes with any valid token: it is anonymous to the origin.

Run the same check we run on our test zone, [`Testing/WAF/waf-check.mjs`](../Testing/README.md#live-check-of-the-waf-rules), on your own zone before rollout. Our results: [Test evidence](evidence.md#cloudflare).

### Header binding

Use [`cloudflare/waf-binding-rule-header.txt`](../cloudflare/waf-binding-rule-header.txt) the same way. It is the cookie rule with the session read from the `authorization` header (lower case, as Cloudflare names it). The header value includes any `Bearer ` prefix, as the publisher's suffix does.

It also blocks a header value that is not exactly one scheme and one token, such as `Bearer <own token> x<stolen bind>` or `Bearer <own token>, <bound value>`. Both end with a stolen `bind` claim, and an origin that reads only the first token would authenticate the sender's own credential. The check uses the `matches` operator, which needs a Business or Enterprise plan; API Shield JWT validation needs Enterprise anyway. For a header without a scheme, change the regular expression as the rule's comment says.

Run `node waf-check.mjs header https://<test-host>` on your zone before rollout.

### Mistakes to avoid when editing a rule

- `is_jwt_valid()` does not exist in WAF rules.
- A missing cookie or claim is not `""`.
- `cookies["sess"][0]` is the **first** of duplicate cookies, so duplicates must be rejected, or `sess=<claim>; sess=<attacker session>` passes.
- The origin must read the session from the same place as the edge: the same cookie name with the same case, or the same header and its whole value, and no other source. An origin that also accepts `SESS=`, a query parameter or a second header sees a session where the rule sees none, and the rule lets the request through as anonymous.

**CORS preflights:** browsers send cross-origin preflights without cookies. Route permitted preflights to a CORS-only handler that checks the origin, requested method and headers, and returns an empty response. An ordinary `OPTIONS` request still requires a JWT.

## Doing it in your own middleware

If you do not use Cloudflare, apply the same checks in your API after verifying the JWT (step 2):

1. Read the session value from exactly one place: the session cookie, or the header for header binding. Reject the request when it appears more than once.
2. With no session value, or an empty one, accept the request (it is anonymous).
3. For header binding, reject a value that is not exactly one scheme and one token, and authenticate with that whole value.
4. Require the `bind` claim to be at least 8 characters, at most half the session value, and the end of the session value. Compare the header value as sent, including any `Bearer ` prefix.

The test backend in [`Testing/Harness/backend/server.py`](../Testing/Harness/backend/server.py) implements both rules (`binding_status` and `header_binding_status`).
