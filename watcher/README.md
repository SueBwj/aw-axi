# Screen activity watcher for ActivityWatch 0.14.2

This is an MPL-2.0 patch for the upstream Swift watcher, not an ActivityWatch distribution. The [0.14.2 release tree](https://github.com/ActivityWatch/activitywatch/tree/v0.14.2) pins the watcher to `12000f58d16b8fc1376af42755c688b3d7157280`. The build script checks the downloaded source archive before applying the patch. It builds a separate arm64 macOS binary with deployment target 12.0 and runs upstream `make test-swift`. It prints the compiler and SDK versions and the output checksum; keep those with the artifact and this repository's commit. It does not install, launch, or sign the watcher with a Keychain identity.

```sh
bash watcher/build.sh "$output_dir"
```

The resulting `aw-watcher-window-screen-activity-v1` preserves the Swift watcher's permission check and run loop. The new recording policy is enabled only when its launcher passes `--screen-activity-policy-v1` after the upstream origin, bucket, hostname and client arguments. It expects a numeric HTTP loopback origin with an explicit port, the `aw-watcher-window` client, and its standard `aw-watcher-window_<hostname>` bucket. It preserves the upstream global and regex title rules, including removal of the URL when the title is excluded. It accepts no app filter other than the exact policy regex `\A\s*(?:loginwindow(?:\.app)?|com\.apple\.loginwindow)\s*\z`; the policy refuses research mode rather than change how it hides data. Do not remove or replace existing filters to make a setup fit.

Before switching any installation, confirm its actual path, runtime, filter behavior and permissions separately. A synthetic test with the upstream service does not verify an installed service, bundled permissions, or private rules. Do not modify a signed ActivityWatch bundle. A rollout needs exactly one window watcher writing to the standard bucket; a second same-host window bucket makes the v2 read ambiguous. Stop the replacement and restore the original launch configuration to roll back. No historical events should be deleted, rewritten, or backfilled.

## Stored classification

In policy mode every observation carries `data.screenActivityPolicy: "v1"` and one `data.screenActivityDisposition`:

| Disposition | Meaning | Other payload fields |
| --- | --- | --- |
| `include` | A known application outside the fixed loginwindow class | `app` and optional `title`, `url`, subject to existing title rules |
| `include-anonymous` | The watcher can determine that the identity is outside the fixed class, but its existing privacy path withholds the identity | None |
| `exclude` | The watcher identified `loginwindow`, `loginwindow.app`, or `com.apple.loginwindow` | None |
| `unknown` | Available identity is missing or conflicts; the observation cannot establish eligibility | None |

Exact, case-insensitive alias checks run before reading window titles or browser tabs. A recognized system bundle ID wins over a localized name; a name matching an alias but a nonmatching bundle ID is insufficient. A non-alias name alone cannot safely classify a hidden sample. A marker has no app, title, URL, PID, hash or pseudonym. The CLI does not accept caller-supplied aliases for this policy.

Classified transitions close the previous heartbeat at the observation boundary before starting the next one, including when it follows within the ordinary debounce window. The sender retains order and retries a failed open without repeating an acknowledged close. No duration is extrapolated beyond the last observation. A lost queue span becomes an unknown interval rather than extending a kept state over missed transitions. The CLI refuses positive unknown and unmarked intervals. A switch during a Taipei day can therefore leave that day unavailable; it does not establish historical coverage.

## Isolated validation

The fixture builds a separate entry point that does not launch the real foreground collector or ask for system permissions. It feeds synthetic observations through the same classifier, title filters, encoding and ordered sender. It uses the fixed Python server and core commits from the ActivityWatch release tree, checksum-verified by `prepare-python.sh`. The source checkout's `/api/0/info` response may report a different product label from the bundled release; it is not a separate API version.

With Python 3.12, `uv`, the requested Node runtime and the CLI's locked npm dependencies installed:

```sh
bash watcher/build.sh "$output_dir" --fixture
bash watcher/prepare-python.sh "$output_dir"
"$output_dir/python/bin/python" watcher/synthetic.py \
  "$output_dir/aw-watcher-window-screen-activity-v1-fixture" "$(command -v node)" "$output_dir"
```

This starts the Python v0 API on an ephemeral numeric loopback port in a scratch home with an in-memory datastore. It checks the 4-second and 7-second outcomes, the unknown failure, and a short exclusion between identical kept applications after a simulated lost response. It also verifies a Taipei midnight split and confirms that private fixture strings never reach the API payload, persisted events, logs, or CLI output. The fixture binary and Python environment are not release artifacts.
