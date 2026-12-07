# Daily screen activity panel integration

This document records the design and integration contract for the separately implemented `daily-screen-activity` panel. It is a downstream consumer of `aw-axi`; it is not part of the `aw-axi` CLI or terminal dashboard, and this repository does not ship the panel implementation.

## Purpose and scope

The panel presents a local user's foreground-window activity for the current calendar day. It uses the `Asia/Taipei` day boundary and reports the union of observed foreground intervals, so overlapping window events are not counted twice. This is an observed-window measure, not a complete account of computer use, idle time, browser activity, or manual timers.

The compact sidebar shows only today's total when a valid record exists. The English-language detail view can show up to five applications and their durations, with three selectable visualizations: sunburst, ranked bars, and a composition strip. It has no date selector and does not expose historical-day queries. With no record, the panel stays hidden rather than presenting a fabricated zero. After a failed refresh, a valid same-day value may remain visible with its last-read time and an explicit stale state; an unavailable value is not reported as success.

## Integration boundary

The original panel implementation uses the installed `aw-axi` 0.1.0 executable through a fixed Node runtime, without shell evaluation. Its configured endpoint is restricted to loopback. It validates the expected single-frame response and distinguishes empty data, missing window data, transport/HTTP failures, timeouts, and unexpected output rather than treating them as a successful zero.

The filtered integration targets `aw-axi` 0.2.0 or newer and validates the [`foreground.v1` JSON contract](../README.md#foreground-window-summary). Pass the panel's exact window hostname, one Taipei midnight-to-anchor range, and all three exclusions: `loginwindow`, `loginwindow.app`, and `com.apple.loginwindow`. Match the endpoint to a numeric loopback address. Wait for a positive range at midnight. Do not parse or subtract rows from the legacy dashboard when the command or schema is unavailable.

Use `totalNs` and the first five entries from the complete ranking for the same snapshot. If `hasAppOverlap` is false, the composition remainder is the total minus the five displayed durations; if it is true, use ranked bars without changing the saved visualization preference. Both `empty` and `all-excluded` clear the last value. `missing-source` and failures are not zero. Use a new cache key or an explicit cache version so an unfiltered value cannot reappear after a failed refresh. The panel migration is separate from this CLI's release.

A 30-minute background refresh maintains a compact same-day summary, with a refresh on startup. Application details are fetched when the detail view is requested. Crossing midnight invalidates yesterday's summary immediately. The panel does not change ActivityWatch settings or write activity events.

## Data minimization

The summary is limited to the day, status, deduplicated foreground duration, read time, and a valid same-day last value. It does not persist application names, window titles, or URLs. Application names are returned only on demand for the bounded detail list; titles and URLs are not part of the panel display. Error logging must not include activity payloads or those identifiers.

This contract describes the panel implementation's intended data handling, not a claim that ActivityWatch itself contains no detailed activity records. Users should treat their ActivityWatch server and its underlying data as private.

## States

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
