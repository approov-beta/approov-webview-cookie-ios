# Testing

[← Back to README](../README.md)

Everything needed to test the library lives in this folder.

```text
Testing/
├── UnitTests/     XCTest unit tests for the package
├── HarnessApp/    iOS app that hosts a real WKWebView for the harness (XcodeGen spec)
├── WAF/           live check of the WAF binding rules on a real Cloudflare zone
└── Harness/
    ├── backend/   local HTTPS API that enforces token and binding, plus its own tests
    ├── web/       the test page and suite.js that run inside the WebView
    ├── runner/    scripts that create a simulator, run the app and collect results
    └── results/   recorded runs (JSON) and SUMMARY.md
```

| Test | What it proves | Time | Needs |
| --- | --- | --- | --- |
| [Unit tests](#unit-tests) | Publisher, page script and binding logic | ~5 min | Xcode |
| [Backend tests](#backend-tests) | The harness API applies the same rules as the WAF | seconds | Python 3 + `cryptography` |
| [WebView harness](#webview-harness) | A real WKWebView sends acceptable tokens in every situation | minutes per mode | Xcode, XcodeGen, Python 3 |

## Unit tests

```sh
SIM="iPhone 17e"   # any installed iPhone simulator: xcrun simctl list devices available
xcodebuild build-for-testing -scheme ApproovWebViewCookie -destination "platform=iOS Simulator,name=$SIM" -derivedDataPath build
# The SDK-layer tests load the Approov framework, which a simulator only accepts with an ad-hoc signature.
codesign --force --sign - build/Build/Products/Debug-iphonesimulator/Approov.framework
xcodebuild test-without-building -scheme ApproovWebViewCookie -destination "platform=iOS Simulator,name=$SIM" -derivedDataPath build
```

With only a simulator name, xcodebuild looks on the newest runtime: pick a name that exists there, or add `,OS=<version>`. The page-script tests run the script in a real WKWebView. WebKit's cookie store can pause for seconds in the test process, so the tests count cookie writes and provider calls and never assert how long something took. The first test can take a minute or two while WebKit starts.

## Live check of the WAF rules

Before rollout, run the binding rules against your own zone. Use a test hostname that carries no real traffic. From [`WAF`](WAF):

1. `node waf-check.mjs keys` writes a throwaway ES256 key. Put `waf-test-jwks.json` into an API Shield token configuration that reads the `__Host-Approov-Token` cookie.
2. Deploy [`origin-worker.js`](WAF/origin-worker.js) on a Custom Domain such as `webview-test.<your-zone>`. It is a stand-in origin that answers every request.
3. Deploy `cloudflare/waf-binding-rule.txt` and `cloudflare/waf-binding-rule-header.txt` as two Block rules, with that host and token configuration ID (keep `/api`, `https://app.example.com`, `sess` and `authorization`). They can run side by side.
4. `node waf-check.mjs https://webview-test.<your-zone>` sends the 30 cookie cases, and `node waf-check.mjs header https://webview-test.<your-zone>` the 19 header cases. 403 means a rule blocked the request; 400 means Cloudflare refused it before the rules (it does that for a repeated `Authorization` header).

Remove the test rules, token configuration, Worker and DNS record when you are done. The files in `WAF/` and `cloudflare/` are identical in the Android repository.

## Backend tests

```sh
pip3 install cryptography
python3 Testing/Harness/backend/test_session_binding.py   # cookie and header binding rules
python3 Testing/Harness/backend/test_signature.py         # ES256 verification of Custom JWTs
```

## WebView harness

Real WKWebView runs against a loopback HTTPS API that rejects missing, expired or tampered tokens, and JWTs that do not match the session cookie or the `Authorization` header. **A passing check means the WebView sent an acceptable Approov token cookie.**

```mermaid
flowchart LR
    Runner["runner/run_ios.py"] -- "creates simulator,<br/>trusts test CA,<br/>launches app" --> App["HarnessApp<br/>(real WKWebView +<br/>cookie publisher)"]
    App -- "loads" --> Suite["web/suite.js<br/>(knows nothing<br/>about the library)"]
    Suite -- "fetch, XHR, images,<br/>forms, WebSockets…" --> Backend["backend/server.py<br/>enforces token<br/>and binding"]
    Backend -- "accept / reject" --> Suite
    Suite -- "check results" --> Runner
    Runner --> Results[("results/*.json")]
```

### Run it

```sh
pip3 install cryptography
brew install xcodegen

# 1. Disposable CA and certificate, valid for two days (never install the CA anywhere else)
python3 Testing/Harness/backend/certificates.py

# 2. Start the test API on ports 18843/18844
python3 Testing/Harness/backend/server.py &

# 3. Build the harness app
(cd Testing/HarnessApp && xcodegen generate && xcodebuild -project ApproovCookieHarness.xcodeproj \
   -scheme ApproovCookieHarness -sdk iphonesimulator -configuration Debug -derivedDataPath build \
   ARCHS=arm64 CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO build)

# 4. Run modes (creates a simulator, trusts the CA there only, deletes it afterwards)
python3 Testing/Harness/runner/run_ios.py 27.0
python3 Testing/Harness/runner/run_ios.py 18.6 mockBound mockHeader

# 5. Tables from results/*.json
python3 Testing/Harness/runner/summarize.py
```

Set `HARNESS_RESULTS_DIR` to save a run outside the recorded results. The runner exits with an error if a mode reports an empty or failing check list.

The harness app injects its own Custom JWT providers through the library's internal SPI (`@_spi(ApproovInternal)`), as the Android harness does through `HarnessPublishers`. Apps cannot do that without opting into the SPI.

<details>
<summary>Running with the real Approov SDK</summary>

```sh
# server.py verifies the Custom JWTs with the account's key set: approov keyset -getJWKS jwks.json
APPROOV_JWKS=jwks.json python3 Testing/Harness/backend/server.py &

APPROOV_CONFIG=... APPROOV_DEV_KEY=... APPROOV_TOKEN_LIFETIME=45 \
  python3 Testing/Harness/runner/run_ios.py 27.0 real realBound realHeader realLong
```

`APPROOV_TOKEN_LIFETIME` is the account's token lifetime plus its grace period (315 s by default). Approov Custom JWTs carry no `iss` claim, so leave `APPROOV_TOKEN_ISSUER` unset unless your account adds one.

</details>

### Modes

| Mode | What it runs |
| --- | --- |
| `mock` | Unbound Custom JWT, 20 s mock lifetime, non-persistent store |
| `mockPersistent` | The same on the default (persistent) store |
| `mockFile` | `file://` page, `SameSite=None` |
| `mockHTML` | `loadHTMLString` with a base URL |
| `mockMulti` | A second WebView sharing the store |
| `mockBound` | Custom JWT bound to the session cookie `sess`, non-persistent store |
| `mockBoundPersistent` | The same on the default store |
| `mockHeader` | Custom JWT bound to the `Authorization` header the page sends |
| `mockHeaderRace` | Requests with two `Authorization` values in flight at once: failed requests and JWT fetches per scenario |
| `mockRejected` | The first two attestations rejected, the third passing: the status calls, what the page is told, and the recovery |
| `real`, `realBound`, `realHeader`, `realLong` | Custom JWTs from the Approov SDK; `realLong` runs 330 s and crosses real expiries |

### What the checks cover

| Suite | Checks |
| --- | --- |
| **Base** (every mode) | 27 checks (26 from a `file://` page): fetch, XHR (async and sync), preflighted POST, images, scripts, iframes, forms, beacons, WebSocket handshakes, cross-site exclusion, HttpOnly, overwrite protection, a concurrent burst, and a freshness loop across token rotations that proves no request ever carries an expired token. |
| **Bound** | +23: requests before login, right after login and in a burst, a session change mid-traffic, logout, relative URLs after a session change, a login followed only by images, a session value too short to bind, rotations, an images-only phase longer than a token lives, and a ceiling on Custom JWT fetches. Results record `bindingStats` (observer silent or not, polls run). |
| **Header** | 14: the same 10 as Android (a JWT before any header, binding, reuse, rotation, XHR, a preflighted cross-origin call, a value too short, a request without the header), plus a `Request` object, a synchronous XHR that cannot be rebound, and a frame from another origin that cannot rebind. |
| **Header race** | 4 scenarios, each with no failed request: rotation, alternation, rotation across origins, alternation one at a time. |
| **Rejected** | 6: a request without the cookie gets `401 token_missing`, the page learns `rejected` and then `active` through `pageScript`, `window.approovStatus` ends `active`, a request after the recovery is accepted, and the app got one call per attestation: rejected, rejected, active. |

A refused request names the reason in its 401 body and in its record (`token_*` or `binding_*`).

### Notes

- **Device time.** Freshness checks use `remaining + clientSkewSeconds`, because mock tokens are minted with the device clock.
- **iOS versions.** iOS 18.6 and 27.0 are the oldest and newest runtimes Xcode 27 can install. The iOS 15 floor is enforced by the compiler's availability checks at deployment target 15.0, not by a run.
- **Recorded results.** `Harness/results/` holds the runs listed in [Test evidence](../docs/evidence.md).

## Continuous integration

[`.github/workflows/ci.yml`](../.github/workflows/ci.yml) runs on every pull request:

1. Package build and unit tests
2. Backend tests, then the harness modes `mockBound` and `mockHeader` on the newest installed iOS runtime

A manual run (**Actions > CI > Run workflow**) adds `mock`, `mockPersistent`, `mockFile`, `mockHTML`, `mockMulti`, `mockBoundPersistent` and `mockHeaderRace`.
