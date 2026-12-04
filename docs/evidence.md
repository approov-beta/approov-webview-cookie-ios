# Test evidence

[← Back to README](../README.md)

What has been verified with the 1.0 code: simulator runs against a local HTTPS API that enforces the JWT and the binding, the real Approov SDK, and live checks of both WAF rules on a Cloudflare zone. How to run them yourself: [Testing](../Testing/README.md). Raw results: [`Testing/Harness/results`](../Testing/Harness/results) ([summary](../Testing/Harness/results/SUMMARY.md)).

## At a glance (3 December 2026)

| Area | Result |
| --- | --- |
| Unit tests | 64 of 64 |
| Test backend rules (cookie and header binding) | 28 of 28 |
| Test backend ES256 verification | 9 of 9 |
| WebView harness, mock provider | 9 modes on iOS 18.6, 26.2 and 27.0: 253 of 253 checks on each |
| WebView harness, real Approov SDK | 4 modes on iOS 27.0 and 3 on iOS 18.6: 205 checks, all passed |
| Attestation rejected | `mockRejected` 6 of 6 on iOS 27.0 and 18.6. Real SDK without a development key: one `onStatus` call per attestation, none per request (below) |
| Cookie-binding WAF rule on a live Cloudflare zone | 30 of 30 cases (the same file as Android) |
| Header-binding WAF rule on a live Cloudflare zone | 19 of 19 cases (the same file as Android) |

In every run, every request the page script held and every image in the freshness loops carried a valid JWT. No request went out without the cookie or with an expired JWT, across renewals.

## WebView harness, mock provider

Mock Custom JWTs with a 20 s lifetime, 150 ms per fetch, and a 45 s request loop, so every run crosses two renewals. Checks per run, all passed:

| Mode | iOS 18.6 | iOS 26.2 | iOS 27.0 |
| --- | --- | --- | --- |
| `mock` (unbound) | ✅ 27 | ✅ 27 | ✅ 27 |
| `mockPersistent` | ✅ 27 | ✅ 27 | ✅ 27 |
| `mockFile` | ✅ 26 | ✅ 26 | ✅ 26 |
| `mockHTML` | ✅ 27 | ✅ 27 | ✅ 27 |
| `mockMulti` | ✅ 28 | ✅ 28 | ✅ 28 |
| `mockBound` (cookie binding) | ✅ 50 | ✅ 50 | ✅ 50 |
| `mockBoundPersistent` | ✅ 50 | ✅ 50 | ✅ 50 |
| `mockHeader` (`Authorization` binding) | ✅ 14 | ✅ 14 | ✅ 14 |
| `mockHeaderRace` | ✅ 4 | ✅ 4 | ✅ 4 |

Each unbound run fetched 4 or 5 JWTs. The least lifetime a request left with in a freshness loop was 4.3 s. Each cookie-bound run fetched 13 JWTs: 11 session changes and 2 renewals.

## Cookie binding: requests the script does not hold

After a login followed only by images, the first image carrying the new binding left this long after the login response. The images before it carried the JWT of the previous session and were rejected; none after it was.

| Data store | iOS 18.6 | iOS 26.2 | iOS 27.0 |
| --- | --- | --- | --- |
| Non-persistent | 0.92 s, polling (observer silent) | 0.92 s, polling (observer silent) | 0.15 s, observer |
| Default (persistent) | 0.31 s, observer | 0.31 s, observer | 0.31 s, observer |

The images-only phase, longer than a JWT lives, was accepted and bound in full on every run: the renewal timer replaced the JWT at least 3.9 s before it expired.

## Header binding

**The header suite** (`mockHeader`) runs Android's 10 checks: a JWT before any header, the first header binds, a request without the header keeps the bound JWT, the same value reuses it, a new value rebinds, an XHR POST, a preflighted cross-origin call, a value too short to bind, and a header route without the header. It adds four for iOS: a `Request` object binds, a synchronous XHR with another value is not rebound (and is rejected), a frame from an origin that is not in `pageOrigins` cannot rebind, and the binding is unchanged after it.

**Two header values in flight** (`mockHeaderRace`, the same scenarios as Android, 150 ms attestations):

| Scenario | iOS 18.6 | iOS 26.2 | iOS 27.0 |
| --- | --- | --- | --- |
| Rotation: 10 old-value requests in flight, then 10 new | 0 failed, 1 JWT fetch | 0 failed, 1 | 0 failed, 1 |
| 20 requests alternating two values | 0 failed, 2 | 0 failed, 4 | 0 failed, 2 |
| Rotation across origins, every request preflighted | 0 failed, 1 | 0 failed, 1 | 0 failed, 1 |
| 10 requests alternating, one at a time | 0 failed, 9 | 0 failed, 9 | 0 failed, 9 |

Before the publisher waited for the previous value's requests, the same run on iOS 27.0 failed 3 of 20 requests in the rotation and 5 of 20 across origins: they reached the wire after the cookie had switched. Android does not need the wait, because its WebView adds the cookie as soon as `shouldInterceptRequest` returns.

## WebView harness, real Approov SDK

An Approov test account, SDK 3.5.3, Custom JWTs signed with the account's ES256 key set `exair-es256`. The test backend held only that key set's public key and verified every JWT. The account's token lifetime is shortened to 30 s (45 s with the grace period) for testing, so the runs cross real renewals.

| Mode | iOS 27.0 | iOS 18.6 | Custom JWTs fetched (27.0 / 18.6) |
| --- | --- | --- | --- |
| `real` (unbound) | ✅ 27 | ✅ 27 | 2 / 2 |
| `realBound` (cookie binding) | ✅ 48 | ✅ 48 | 11 / 11 |
| `realHeader` (`Authorization` binding) | ✅ 14 | ✅ 14 | 6 / 6 |
| `realLong` (unbound, 330 s) | ✅ 27 | not run | 10 |

`realBound` runs the cookie suite without the two checks that count mock fetches. On iOS 18.6 it followed the session cookie by polling (the observer of the non-persistent store was silent), on iOS 27.0 through the observer. After a login followed only by images, the first bound image left 0.61 s after the login response on both.

In `realLong` the publisher renewed the JWT about every 34 s. The least lifetime a request left with was 11.0 s. Every fetch succeeded.

## Attestation rejected (4 December 2026)

The harness mode `mockRejected` rejects the first two Custom JWT fetches and passes the third. The page keeps calling its API meanwhile. The harness app runs `status.pageScript` from `onStatus` and after each page load, as [How it works](how-it-works.md#when-attestation-fails) shows.

| Runtime | Checks | `onStatus` calls |
| --- | --- | --- |
| iOS 27.0 | ✅ 6 of 6 | `rejected`, `rejected`, `active` |
| iOS 18.6 | ✅ 6 of 6 | `rejected`, `rejected`, `active` |

The page got `401 token_missing` while rejected, learned `rejected` and then `active` through the `approov:status` event, and its next request was accepted.

With the real SDK and no development key, the simulator fails attestation. In one `real` run on iOS 27.0 the page made 87 requests and the publisher attested 6 times, 2 s to 30 s apart. `onStatus` got 6 `rejected` calls, each with its own ARC, and none for the requests in between. With the development key, `real` passed 27 of 27 on the same build, and `mock`, `mockBound` and `mockHeader` passed again on iOS 27.0 (27, 50 and 14 checks).

A page that calls the page-script handler itself during a rejection gets only `not prepared` (unit test), never the ARC or reasons.

## Cloudflare

The WAF rules in [`cloudflare/`](../cloudflare) and the check in [`Testing/WAF`](../Testing/WAF) are the same files as in the Android repository. On 3 December 2026 both rules, exactly as committed (only the host and the token configuration ID replaced), ran side by side on a test hostname of an Enterprise zone with API Shield, behind a stand-in origin:

- **Cookie rule, 30 of 30:** the `bind` claim, the 8-character minimum, the at-most-half bound for even and odd session lengths, duplicated token and session cookies in both orders, expired, tampered, foreign-key and unsigned tokens, the host, path and preflight scope, an upper-case path, and 150 padding headers.
- **Header rule, 19 of 19:** a matching header, a wrong or missing `bind`, the length bounds, the sender's own token followed by text that ends with a stolen `bind`, the same with a comma and the bound value, a value without a scheme, a duplicated token cookie, 150 padding headers, an upper-case path, a permitted preflight, and a POST.
- Cloudflare refuses a request with `Authorization` sent twice with 400, before the rules run, so the rule's own duplicate check is a second line of defence.

The rules check the cookie and the headers of the request, so the platform that sent it does not matter. The runs were made from the Android repository.

## Not yet verified

- A physical iPhone.
- The real SDK with the account's normal 5-minute lifetime.
- A device with a wrong clock against the real SDK.
