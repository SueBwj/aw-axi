# Daily screen activity panel integration

This document records the design and integration contract for the separately implemented `daily-screen-activity` panel. It is a downstream consumer of `aw-axi`; it is not part of the `aw-axi` CLI or terminal dashboard, and this repository does not ship the panel implementation.

## Purpose and scope

The panel presents a local user's foreground-window activity for the current calendar day. It uses the `Asia/Taipei` day boundary and reports the union of observed foreground intervals, so overlapping window events are not counted twice. This is an observed-window measure, not a complete account of computer use, idle time, browser activity, or manual timers.

The compact sidebar shows only today's total when a valid record exists. The English-language detail view can show up to five applications and their durations, with three selectable visualizations: sunburst, ranked bars, and a composition strip. It has no date selector and does not expose historical-day queries. With no record, the panel stays hidden rather than presenting a fabricated zero. After a failed refresh, a valid same-day value may remain visible with its last-read time and an explicit stale state; an unavailable value is not reported as success.

## Integration boundary

The original panel implementation uses the installed `aw-axi` 0.1.0 executable through a fixed Node runtime, without shell evaluation. Its configured endpoint is restricted to loopback. It validates the expected single-frame response and distinguishes empty data, missing window data, transport/HTTP failures, timeouts, and unexpected output rather than treating them as a successful zero.

The historical filtered integration targets `aw-axi` 0.2.0 and the [`foreground.v1` JSON contract](../README.md#foreground-window-summary). That integration queries the original numeric loopback source and passes three `--exclude-app` flags: `loginwindow`, `loginwindow.app`, and `com.apple.loginwindow`. It cannot judge an empty application name. Its cached value and error handling do not carry into the v2 integration.

For the planned [v2 integration](../README.md#screen-activity-policy-opt-in), pass the exact host, one positive `Asia/Taipei` midnight-to-anchor range, and `--screen-activity-policy v1 --screen-activity-store <private-path>`. Do not pass legacy exclusion or HTTP endpoint flags. v2 reads one live private watcher and never uses the old ActivityWatch bucket as a fallback. The panel migration is separate from this CLI's release.

On `ok`, use `totalNs` from that snapshot. Only when `appBreakdown` is `available` may the panel show the top five apps and visualizations. If `hasAppOverlap` is false, the composition remainder is the total minus the displayed durations; if true, use ranked bars without changing the saved preference. With `appBreakdown: "unavailable"`, show only the exact summary and detail total, with no app rows or distribution and no change to the saved preference.

For v2, `all-excluded` is a known zero; `empty` is no record. `missing-source`, unknown or malformed data, a failed write, and incomplete coverage do not report zero or keep an earlier value visible. Change the cache version so errors and day changes cannot resurrect v1 or same-day invalidated values. Do not label a partial day after switching collectors as a whole-day result.

A 30-minute background refresh maintains a compact same-day summary, with a refresh on startup. Application details are fetched when the detail view is requested. Crossing midnight invalidates yesterday's summary immediately. The panel does not change ActivityWatch settings or write activity events.

## Data minimization

The summary is limited to the day, status, deduplicated foreground duration, and read time. A retained same-day stale value belongs to the historical behavior, not to v2. It does not persist application names, window titles, or URLs. Application names are returned only on demand for the bounded detail list; titles and URLs are not part of the panel display. Error logging must not include activity payloads or those identifiers.

This contract describes the panel implementation's intended data handling, not a claim that ActivityWatch itself contains no detailed activity records. Users should treat their ActivityWatch server and its underlying data as private.

## Historical panel states

This table describes the original integration. Apply the v2 state and cache rules above when migrating.

| Condition | Sidebar | Detail behavior |
| --- | --- | --- |
| A valid record exists today | Show the foreground total | Show today's total and at most five application rows |
| No activity was recorded today | Hide the panel | Do not fabricate a zero-valued activity result |
| Initial read or window data is unavailable | Hide unless a valid same-day value is retained | Explain the unavailable state and offer retry |
| Refresh fails with a valid same-day value | Retain the value, mark it not updated, and show its read time | Keep failure distinct from a fresh result and offer retry |
| Day changes | Remove the previous day's summary | Do not offer yesterday as a selectable date |

## Verification record

The PERS-25 implementation report records 11 Node tests against a temporary synthetic HTTP service and the real `aw-axi` 0.1.0 executable, covering loopback validation, overlapping-interval union, day clipping, top-five truncation, empty and missing-window data, HTTP and connection failures, timeout, malformed/version-mismatched output, midnight invalidation, and sensitive-field persistence/logging. PERS-28 later updated the panel's English copy, visualization choices, and refresh interval to 30 minutes. The PERS-25 report also records a clean `lint_panel` result and successful sidebar placement.

Its visual checks used a synthetic render page at 1280×800, including light/dark appearance, a narrow card, retained-stale data, and an unavailable state. The report explicitly says it did not capture the host's installed sidebar, did not separately verify 1440×900 or the system reduced-motion setting, and did not run an independent TypeScript compiler. These are limits of that verification record, not claims this repository has independently revalidated the panel.

The panel source is maintained in the separate personal project. Its eight files cover the manifest, shared model and Taipei-date helper, runner, server, sidebar, detail view, and styling; they depend on the panel host rather than this CLI repository. This repository contains this integration and design note only, not a duplicate of host-specific implementation files. No activity samples, application names, window titles, URLs, or personal screenshots are included.
