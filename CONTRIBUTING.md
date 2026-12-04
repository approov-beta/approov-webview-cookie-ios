# Contributing

Thanks for helping improve the library.

## Workflow

1. Create a branch from `main`: `feature/<topic>`, `fix/<topic>` or `docs/<topic>`.
2. Make your change, with tests.
3. Run the checks below.
4. Open a pull request using the template. CI must be green before merging.
5. After merging, delete the branch.

## Checks to run before a pull request

```sh
xcodebuild test -scheme ApproovWebViewCookie -destination "platform=iOS Simulator,name=iPhone 17"   # any installed simulator
python3 Testing/Harness/backend/test_session_binding.py
python3 Testing/Harness/backend/test_signature.py
```

For changes to the publisher, the page script or binding, also run the relevant [WebView harness](Testing/README.md#webview-harness) modes.

## Keep the two platforms in step

This library exists for iOS and [Android](https://github.com/approov-beta/approov-webview-cookie-android). Some files **must stay identical** in both repositories:

- `cloudflare/` (the two WAF rules)
- `Testing/WAF/`
- `Testing/Harness/backend/mocktoken.py`, `Testing/Harness/runner/summarize.py`
- `docs/backend-setup.md`

If you change one of them, make the same change in the other repository.

## Changelog and docs

- Add a line under the unreleased version in [CHANGELOG.md](CHANGELOG.md), in the right section (Added, Changed, Fixed, Security). Describe what changes for users, not how it was built.
- Update the guide in [`docs/`](docs) that covers your change. Keep the README short: it is the entry point, not the reference.

## Commit messages

Use the imperative mood ("Add header binding", not "Added header binding"), keep the subject under about 72 characters, and explain the why in the body.
