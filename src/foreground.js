import { AxiError, exitCodeForError } from "axi-sdk-js";
import { Temporal } from "temporal-polyfill";
import { createClient, getBuckets, queryBucket } from "./client.js";
import { baseUrlFrom } from "./options.js";
import { readScreenActivitySource } from "./screen-activity-source.js";
import { localToInstant, timeZoneFrom, unionMs as unionIntervals } from "./time.js";

const FORMAT = "activitywatch-axi.foreground.v1";
const POLICY_FORMAT = "activitywatch-axi.foreground.v2";
const POLICY_OPTION = "--screen-activity-policy";
const POLICY_ZONE = "Asia/Taipei";
const LOGINWINDOW = new Set(["loginwindow", "loginwindow.app", "com.apple.loginwindow"]);
const DATA_ERROR = "INVALID_DATA";
const READ_LIMIT = 10000;
const MAX_NS = BigInt(Number.MAX_SAFE_INTEGER);
const EVENT_TIMESTAMP = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:[0-5]\d(?:\.\d{1,9})?(?:Z|[+-]\d{2}:\d{2})$/i;

function encode(data, policy) {
  return JSON.stringify({ format: policy ? POLICY_FORMAT : FORMAT, ...data });
}

export function usesForegroundPolicy(argv) {
  for (const arg of argv) {
    if (arg === "--") break;
    if (arg === POLICY_OPTION || arg.startsWith(`${POLICY_OPTION}=`)) return true;
  }
  return false;
}

export function formatForegroundError(error, policy = false) {
  return {
    output: encode({ status: "error", code: error instanceof AxiError ? error.code : "UNKNOWN",
      ...(error instanceof AxiError ? { message: policy && error.code === "VALIDATION_ERROR"
        ? "Invalid foreground arguments; see foreground --help" : error.message } : {}) }, policy) + "\n",
    exitCode: exitCodeForError(error),
  };
}

export async function foreground(flags) {
  const policy = flags["screen-activity-policy"] !== undefined;
  const store = flags["screen-activity-store"];
  if ((policy && (flags["screen-activity-policy"] !== "v1" || !store ||
      flags["exclude-app"] !== undefined || flags["base-url"] !== undefined)) || (!policy && store !== undefined)) {
    throw new AxiError("Use v1 with --screen-activity-store instead of --exclude-app or --base-url", "VALIDATION_ERROR");
  }
  const baseUrl = policy ? null : baseUrlFrom(flags);
  if (baseUrl && !["127.0.0.1", "[::1]"].includes(new URL(baseUrl).hostname)) {
    throw new AxiError("foreground requires a loopback IP (127.0.0.1 or [::1])", "VALIDATION_ERROR");
  }
  const timeZone = timeZoneFrom(flags);
  const start = localToInstant(flags.start, timeZone);
  const end = localToInstant(flags.end, timeZone);
  const rangeNs = end.epochNanoseconds - start.epochNanoseconds;
  if (rangeNs <= 0n || rangeNs > MAX_NS) {
    throw new AxiError("--end must follow --start within a range of at most 2^53 − 1 nanoseconds", "VALIDATION_ERROR");
  }
  if (policy) {
    const day = start.toZonedDateTimeISO(POLICY_ZONE);
    if (timeZone !== POLICY_ZONE || !day.equals(day.startOfDay()) ||
        end.epochNanoseconds > day.add({ days: 1 }).epochNanoseconds) {
      throw new AxiError("Use one Asia/Taipei range starting at local midnight", "VALIDATION_ERROR");
    }
  }
  if (!flags.host.trim()) throw new AxiError("--host requires a nonempty hostname", "VALIDATION_ERROR");
  const excluded = new Set((flags["exclude-app"] ?? []).map(normalizeApp));
  if (excluded.has("")) throw new AxiError("--exclude-app requires a nonempty app identifier", "VALIDATION_ERROR");

  const signal = AbortSignal.timeout(8000);
  try {
    if (policy) {
      const source = await readScreenActivitySource(store, flags.host, signal);
      return encode(source ? summarizePolicy(source, start.epochNanoseconds, end.epochNanoseconds) : { status: "missing-source" }, true);
    }
    const client = createClient(baseUrl, signal, { directConnection: true });
    const readOptions = { parse: parseForegroundJson, dataError: DATA_ERROR, singlePeriod: true };
    const buckets = await getBuckets(client, readOptions);
    const bucket = findWindowBucket(buckets, flags.host);
    if (!bucket) return encode({ status: "missing-source" });
    // ActivityWatch uses POST for this read-only query. No other bucket is queried.
    const events = await queryBucket(client, bucket, start, end, readOptions);
    return encode(summarize(events, start.epochNanoseconds, end.epochNanoseconds, excluded));
  } catch (error) {
    if (signal.aborted) throw new AxiError(policy ? "The local watcher did not complete the read in time" :
      "ActivityWatch did not complete the foreground read in time", "TIMEOUT");
    throw error;
  }
}

function parseForegroundJson(text) {
  try {
    return JSON.parse(text);
  } catch {
    throw new AxiError("ActivityWatch returned invalid foreground JSON", DATA_ERROR);
  }
}

function findWindowBucket(buckets, host) {
  const matches = [];
  for (const [id, bucket] of Object.entries(buckets)) {
    if (typeof bucket?.type !== "string" || !bucket.type) {
      throw new AxiError("ActivityWatch returned invalid bucket metadata", DATA_ERROR);
    }
    if (bucket.type !== "currentwindow") continue;
    if (typeof bucket.hostname !== "string" || !bucket.hostname.trim() || bucket.id !== id || !id.trim()) {
      throw new AxiError("ActivityWatch returned invalid window source metadata", DATA_ERROR);
    }
    if (bucket.hostname === host) matches.push(id);
  }
  if (matches.length > 1) {
    throw new AxiError("More than one window source matches --host; no events were read", "AMBIGUOUS");
  }
  return matches[0];
}

function normalizeApp(app) {
  return app.trim().toLowerCase();
}

function eventStartNs(timestamp) {
  if (typeof timestamp === "string" && EVENT_TIMESTAMP.test(timestamp)) {
    try {
      return Temporal.Instant.from(timestamp).epochNanoseconds;
    } catch (error) {
      if (!(error instanceof RangeError)) throw error;
    }
  }
  throw invalidEvent();
}

function invalidEvent() {
  return new AxiError("ActivityWatch returned an invalid window interval or application identifier", DATA_ERROR);
}

function validApp(app) {
  return typeof app === "string" && app.trim() && !/[\u0000-\u001f\u007f-\u009f]/.test(app.trim());
}

function invalidPolicyInterval() {
  return new AxiError("The private screen activity source returned an invalid or unknown interval", DATA_ERROR);
}

function policyWindow(window) {
  if (window === null || typeof window !== "object" || Array.isArray(window)) throw invalidPolicyInterval();
  const { disposition, app } = window;
  const fields = Object.keys(window);
  if (disposition === "include") {
    if (fields.length !== 2 || !validApp(app) || LOGINWINDOW.has(normalizeApp(app))) throw invalidPolicyInterval();
  } else if (fields.length !== 1 || (disposition !== "exclude" && disposition !== "include-anonymous")) {
    throw invalidPolicyInterval();
  }
  return window;
}

function summarizePolicy(source, start, end) {
  if (source.status === "empty") return { ...breakdown(0, new Map(), false), appBreakdown: "available" };
  const from = BigInt(source.fromMs) * 1_000_000n;
  const through = BigInt(source.throughMs) * 1_000_000n;
  if (from > start || through < end) {
    throw new AxiError("The local watcher does not cover the requested range", "INCOMPLETE");
  }
  const covered = [];
  const kept = [];
  const excluded = [];
  const byApp = new Map();
  let anonymous = false;
  for (const interval of source.intervals) {
    if (!Number.isSafeInteger(interval?.startMs) || !Number.isSafeInteger(interval?.endMs) ||
        Object.keys(interval).length !== 3 || interval.startMs < source.fromMs ||
        interval.endMs > source.throughMs || interval.startMs >= interval.endMs) throw invalidPolicyInterval();
    const lower = BigInt(interval.startMs) * 1_000_000n;
    const upper = BigInt(interval.endMs) * 1_000_000n;
    const a = lower < start ? start : lower;
    const b = upper > end ? end : upper;
    if (b <= a) continue;
    const window = policyWindow(interval.window);
    if (covered.length + 1 >= READ_LIMIT) throw new AxiError("Too many intervals to verify a complete read", "INCOMPLETE");
    const piece = { start: Number(a - start), end: Number(b - start) };
    covered.push(piece);
    if (window.disposition === "exclude") {
      excluded.push(piece);
      continue;
    }
    kept.push(piece);
    if (window.disposition === "include-anonymous") anonymous = true;
    else {
      if (!byApp.has(window.app)) byApp.set(window.app, []);
      byApp.get(window.app).push(piece);
    }
  }
  const coverage = unionIntervals(covered).union;
  const totalNs = unionIntervals(kept).union;
  // The sum double-counts only time observed with both eligibility decisions.
  if (coverage < totalNs + unionIntervals(excluded).union) throw invalidPolicyInterval();
  if (coverage !== Number(end - start)) {
    throw new AxiError("The local watcher has an unobserved interval in the requested range", "INCOMPLETE");
  }
  if (anonymous) return { status: "ok", totalNs, appBreakdown: "unavailable" };
  return { ...breakdown(totalNs, byApp, covered.length > 0), appBreakdown: "available" };
}

function summarize(events, startNs, endNs, excluded) {
  if (events.length >= READ_LIMIT) {
    throw new AxiError("Too many window events to verify a complete summary; narrow the range", "INCOMPLETE");
  }
  const intervals = [];
  const byApp = new Map();
  let observed = false;
  for (const event of events) {
    const at = eventStartNs(event?.timestamp);
    if (typeof event.duration !== "number" || event.duration < 0) throw invalidEvent();
    // Quantize the API's floating-point seconds once, then compare integer endpoints.
    const duration = Math.round(event.duration * 1e9);
    if (!Number.isSafeInteger(duration)) throw invalidEvent();
    const clippedStart = at < startNs ? startNs : at;
    const until = at + BigInt(duration);
    const clippedEnd = until > endNs ? endNs : until;
    if (clippedEnd <= clippedStart) continue;
    const app = event.data?.app;
    if (!validApp(app)) throw invalidEvent();
    observed = true;
    if (excluded.has(normalizeApp(app))) continue;
    const piece = { start: Number(clippedStart - startNs), end: Number(clippedEnd - startNs) };
    intervals.push(piece);
    if (!byApp.has(app)) byApp.set(app, []);
    byApp.get(app).push(piece);
  }

  return breakdown(unionIntervals(intervals).union, byApp, observed);
}

function breakdown(totalNs, byApp, observed) {
  const apps = Array.from(byApp, ([app, pieces]) => ({ app, durationNs: unionIntervals(pieces).union }))
    .sort((a, b) => b.durationNs - a.durationNs || (a.app < b.app ? -1 : a.app > b.app ? 1 : 0));
  const sumByApp = apps.reduce((sum, row) => sum + BigInt(row.durationNs), 0n);
  const status = apps.length ? "ok" : observed ? "all-excluded" : "empty";
  return { status, totalNs, apps, hasAppOverlap: sumByApp > BigInt(totalNs) };
}
