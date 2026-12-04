# Troubleshooting

[← Back to README](../README.md)

## Setup

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| `fetch` and XHR requests carry no cookie, or an expired one | The WebView is not attached | Call `publisher.attach(to: webView)` before the first load. |
| A navigation to a protected host has no cookie | No navigation delegate prepares it | `ApproovCookieNavigationDelegate(publisher:forward:).install(on: webView)`, or call `publisher.decidePolicy(for:decisionHandler:)` from your own delegate. |
| No navigation delegate callbacks at all, `webView.navigationDelegate` is `nil` | The delegate was assigned straight to the weak `navigationDelegate` property and released | Use `install(on:)`. See [Configuration](configuration.md#navigation-delegate). |
| Your own navigation delegate callbacks are not called | `forward` was set after the delegate was assigned | Set `forward` before the delegate goes onto the WebView. |
| `prepare()` takes tens of seconds | `prepare()` ran against a data store that no WebView uses yet, so it waits for WebKit's networking process | Call `attach(to:)` before the first `prepare()`. |
| Creating the publisher stops with a precondition failure | A URL instead of a host, an invalid cookie or header name, or header binding without HTTPS `pageOrigins` | Pass hostnames such as `"api.example.com"`, and the exact origins of your pages, such as `"https://shop.example.com"`. |
| `attach(to:)` stops with a precondition failure about another publisher | The WebView's `WKWebViewConfiguration` was used with an earlier publisher | Create a new `WKWebViewConfiguration` for the WebViews of a new publisher. |

## Requests rejected by the backend

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| Every protected request gets `401` without a JWT, and the status is rejected | The device failed attestation. On a simulator: no development key | Pass the development key in debug builds with `initialize(config:developmentKey:)`. On a device, log the ARC and rejection reasons from the status. See [When attestation fails](how-it-works.md#when-attestation-fails). |
| Every protected request is rejected | Custom JWTs are not enabled, or the backend reads the token from a header only, or it holds the wrong key | Follow [Backend setup](backend-setup.md): enable Custom JWTs, read the `__Host-Approov-Token` cookie, use the key from `approov keyset -getJWKS`. |
| Every Custom JWT fetch fails with `disabled` | Custom JWTs are not enabled for the account | `approov customjwt -setEnabled`. |
| The WebView's JWT is also accepted by the native API | No dedicated Custom JWT key set, so both are signed with the account secret | Run the `approov keyset` steps in [Backend setup](backend-setup.md#1-approov-account). |
| Your own verifier rejects real Custom JWTs for the issuer | Approov Custom JWTs carry no `iss` claim | Do not require an issuer, or add one through `claims`. |
| A `file://` or custom-scheme page sends no cookie | `SameSite=Strict` (the default) is not sent from a page that is not same-site with the API | `configuration.sameSite = .none`. |
| A navigation arriving from an identity or payment provider on another site has no cookie | `SameSite=Strict` is not sent on cross-site top-level navigations | Keep the document hosts out of the protected hosts and protect only the API hosts. `sameSite` applies to every protected host, so `.lax` would weaken the API hosts too. |
| Requests go out without a JWT for a few seconds after a failure | The wait after a failed fetch (2 s, doubling to 30 s) | Expected. The next request or the timer tries again after the wait. |

## Session binding

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| Bound requests always rejected | The session value is too short, missing or duplicated, so there is no binding | Use one session cookie or header with a value of 32 characters or more. |
| Images right after a login are rejected for up to about a second | Requests the script does not hold carry the JWT of the previous session until the new one is written (observer or 1 s polling) | Expected. Make the first requests after a login `fetch` or XHR calls, which wait for the new JWT. |
| Header-bound requests rejected right after login | The login response set the credential, but the next request did not send it | The JWT follows the header the page sends. Check that the page sends the header on the protected calls. |
| Header binding never applies | The page is not served from one of `pageOrigins`, or the requests are synchronous XHR or come from a worker | List the exact page origins. Use `fetch` or asynchronous XHR from the page. |
| Many attestations, slow requests | The page sends two different values of the bound header to the protected hosts at the same time | Use one credential per WebView for the protected hosts. See [Two values at once](session-binding.md#two-values-at-once). |

## Pages behind bot management

If Cloudflare challenges or Turnstile flag your page, the page script (which wraps `fetch` and `XMLHttpRequest`) may be the reason. Test those pages in the WebView before rollout.

## Still stuck?

Run the [test harness](../Testing/README.md) against your setup, or open an issue with the publisher's log output (`configuration.log`).
