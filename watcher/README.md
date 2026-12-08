# Screen activity watcher for ActivityWatch 0.14.2

This MPL-2.0 patch targets the Swift watcher pinned by the [ActivityWatch 0.14.2 release tree](https://github.com/ActivityWatch/activitywatch/tree/v0.14.2) at `12000f58d16b8fc1376af42755c688b3d7157280`. The build checks the source archive, compiles the separate watcher for arm64 macOS (deployment target 12.0), and runs upstream `make test-swift`. It prints the SDK, compiler version and binary checksum. Keep those with the artifact and this repository's commit. The build does not install, launch, or sign the watcher with a Keychain identity.

```sh
bash watcher/build.sh "$output_dir"
```

## Two sources from one watcher

The normal watcher keeps its original ActivityWatch `currentwindow` bucket and existing title protection. To add the private source, the launcher passes `--screen-activity-policy-v1 --screen-activity-store <absolute-path>` after the upstream origin, bucket, hostname and client arguments. Use a user-owned, unsynced local directory, with an existing parent and a short enough full path for a Unix socket. The watcher creates the final directory with mode `0700` and refuses extended ACL entries on the directory, private files or socket. It refuses to start if another watcher already holds the store lock. Only the live producer serves the private snapshot, and only to the same user. The legacy ActivityWatch origin must be numeric HTTP loopback with an explicit port. The watcher checks that a preexisting standard window bucket belongs to that client and host before sending it a heartbeat.

The new stream is not an ActivityWatch bucket. It is not sent to ActivityWatch and does not join its queries, exports, or sync. Existing `foreground.v1`, TUI and `uncategorized` readers still see the original shape and limitations. For example, v1 cannot make a total when its original input contains a positive-duration private window with a blank app. No synthetic app name is added for that case. The new producer and reader do not use v1 as a fallback.

The existing `--exclude-title` and `--exclude-titles` options continue to strip the source title and URL from legacy heartbeats. The private stream never stores either field. The policy accepts no app filter other than the exact approved regex `\A\s*(?:loginwindow(?:\.app)?|com\.apple\.loginwindow)\s*\z`; it refuses research mode rather than change how that mode hides data. Do not remove existing filters to make a setup fit.

## Private intervals

| Classification | Meaning | Further activity data |
| --- | --- | --- |
| `include` | A known application outside the fixed loginwindow class | The already-visible application name |
| `include-anonymous` | The watcher knows the identity is outside the fixed class, but its privacy handling withholds it | None |
| `exclude` | An exact `loginwindow`, `loginwindow.app`, or `com.apple.loginwindow` identity | None |
| `unknown` | Available identity conflicts, is missing, or an observation gap makes the time unverifiable | None |

Alias checks are case-insensitive and use the bundle identifier and trimmed display name before privacy handling. A recognized system bundle identifier takes precedence over a localized name. A name matching an alias but a nonmatching bundle identifier is insufficient. A non-alias name alone cannot safely classify a hidden sample. The new stream includes no bundle identifiers, PIDs, hashes, or pseudonyms. When Chromium does not provide a front window or a readable mode, the legacy heartbeat keeps only its application name. The private stream records anonymous inclusion if eligibility is known. Likewise, only the legacy heartbeat uses the bundle identifier as a fallback when the display name is missing.

The private producer closes intervals at the capture time and does not bridge a known gap. It records sleep or an overdue observation as unknown. It saves in observation order without blocking legacy heartbeat capture. Its snapshot keeps only the current and prior Taipei day while it runs. Snapshot and staging file share a 16 MiB bound. Write failure, over-capacity state, invalid ownership, lost coverage, and an inactive producer do not yield an older total. If a failed store cannot rewrite a snapshot containing expired records, it removes that private snapshot once it can do so safely. A known first observation has no duration and reports no records; an unknown observation or partial coverage does not report zero. On restart, time since the last saved observation is unknown; do not assume the transition day is available. If the store is private and the watcher holds its lock but cannot decode or validate the previous snapshot, it preserves those bytes, withholds v2, and continues legacy writes. Stopping the watcher prevents further writes; it does not erase existing data.

Before switching a real installation, confirm its actual runtime, private rule behavior and permissions separately. Do not replace anything inside a signed ActivityWatch bundle, overwrite existing settings, or start a second foreground writer. Roll back by stopping the replacement and restoring the original launch configuration, without modifying ActivityWatch history.

## Isolated validation

With Python 3.12, `uv`, Node 24 and the CLI's locked npm dependencies installed:

```sh
bash watcher/build.sh "$output_dir" --fixture
bash watcher/prepare-python.sh "$output_dir"
"$output_dir/python/bin/python" watcher/synthetic.py \
  "$output_dir/aw-watcher-window-screen-activity-v1-fixture" "$(command -v node)" "$short_scratch_dir"
```

The fixture has a separate executable entry and does not read the real foreground or ask for OS permissions. It runs synthetic browser observations through the production adapter, writes a temporary private stream, and sends legacy heartbeats to the fixed Python API v0 with its default Peewee storage in a disposable home. It checks exact 4- and 7-second totals, refusal of unknown intervals, a 250 ms exclusion between identical apps, legacy retry after a lost acknowledgement, and gaps and long intervals spanning Taipei dates. It also checks legacy private-browser behavior, identity-only socket refresh, single-writer startup, Darwin ACLs, expiry after failed writes, storage limits, and the legacy sender during a blocked private write. The fixture and Python environment are not release artifacts. The source archive's `info` product label is not an independent API version.
