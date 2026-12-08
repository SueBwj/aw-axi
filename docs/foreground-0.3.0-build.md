# Foreground 0.3.0 local build record

This record identifies a controlled local build, not a public release. The source for both artifacts is the merged commit `444ba50f9c6583dac3db5779c7910790e54c561c`. The CLI package and `--version` report `0.3.0`. The watcher implements screen activity policy v1 and targets arm64 macOS 12.0 or later. It is separate from the ActivityWatch application bundle.

| Artifact | SHA-256 |
| --- | --- |
| `activitywatch-axi-0.3.0-444ba50.tar.gz` | `25510a280d5f27a3cf7614f3793c2ad5206979694f783c9d2f269e672d7b025c` |
| `aw-watcher-window-screen-activity-v1-444ba50-darwin-arm64` | `e7fdaee87b4fefbd77269d34eb189d78c6c1159bb527902334cabca46e994324` |

The CLI archive is a `git archive` of that commit, compressed with `gzip -n`; it includes `package-lock.json`. `npm ci` installed `axi-sdk-js` 0.1.14, `@toon-format/toon` 2.3.1, `temporal-polyfill` 1.0.8, `temporal-spec` 1.0.1 and `temporal-utils` 1.0.4. The watcher build uses the upstream watcher revision and source checksum pinned in `watcher/build.sh`; its Python test environment uses the pinned sources and constraints in `watcher/prepare-python.sh` and `watcher/python-constraints.txt`. The watcher was built with Apple Swift 6.4.2 and the macOS 27.2 SDK. The checksum identifies this particular binary, not all builds from the same source.

On arm64 macOS, the archive was installed with Node 24.11.0 and `npm ci`. The repository's synthetic Node gate passed all 107 tests. `watcher/build.sh` passed the upstream Swift test, and the separately compiled fixture passed the isolated Swift/Python scenarios with the archive's CLI. Exclusion yielded 4 seconds, anonymous inclusion yielded 7 seconds without an app breakdown, and unknown activity returned `INVALID_DATA`. A 250 ms exclusion between retained intervals yielded 3.75 seconds; a fully excluded interval yielded zero.

The fixture uses synthetic observations; it is not the production watcher binary. No real activity, installed browser permissions, private rules, target-machine installation or actual launch behavior was checked. Do not infer that a screen activity panel is restored from this build record. Any public release, signing, permissions change or installation requires its own authorization.
