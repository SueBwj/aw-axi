import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { once } from "node:events";
import { createServer } from "node:http";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const exec = promisify(execFile);
const bin = fileURLToPath(new URL("../bin/aw-axi.js", import.meta.url));
const host = "fixture-mac";
const id = `aw-watcher-window_${host}`;
const bucket = { id, hostname: host, type: "currentwindow", client: "aw-watcher-window" };
const range = ["--start", "2026-11-16", "--end", "2026-11-16T00:00:07", "--timezone", "Asia/Taipei"];
const optIn = "--screen-activity-policy=v1";
const format = "activitywatch-axi.foreground.v2";
const details = { appBreakdown: "available", apps: [], hasAppOverlap: false };

function windowEvent(timestamp, duration, disposition, data = {}) {
  return { timestamp, duration, data: { screenActivityPolicy: "v1", screenActivityDisposition: disposition, ...data } };
}

const midnight = "2026-11-16T00:00:00+08:00";
const editor = windowEvent(midnight, 4, "include", {
  app: "Fixture Editor", title: "FIXTURE_PRIVATE_TITLE", url: "https://example.test/FIXTURE_PRIVATE_URL",
});

async function setup(t) {
  const state = { buckets: { [id]: bucket }, events: [], reads: [] };
  const server = createServer(async (req, res) => {
    const raw = [];
    for await (const chunk of req) raw.push(chunk);
    const path = `${req.method} ${req.url}`;
    state.reads.push({ path, ...(raw.length ? { body: JSON.parse(Buffer.concat(raw)) } : {}) });
    res.setHeader("Content-Type", "application/json");
    if (path === "GET /api/0/buckets/") return res.end(JSON.stringify(state.buckets));
    if (path === "POST /api/0/query/") return res.end(JSON.stringify([state.events]));
    res.writeHead(405).end();
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => new Promise((resolve, reject) => server.close(error => error ? reject(error) : resolve())));
  return { state, baseUrl: `http://127.0.0.1:${server.address().port}` };
}

async function read(baseUrl, args = [...range, optIn]) {
  const { stdout, stderr, code = 0 } = await exec(process.execPath,
    [bin, "foreground", "--base-url", baseUrl, "--host", host, ...args],
    { env: { ...process.env, AWAXI_REFUSE_5600: "1" }, timeout: 12000 }).catch(error => {
    if (typeof error.code !== "number") throw error;
    return error;
  });
  assert.equal(stderr, "");
  assert.doesNotMatch(stdout, /FIXTURE_PRIVATE|example\.test/);
  return { exit: code, json: JSON.parse(stdout) };
}

async function expectError(baseUrl, code, exit = 1, args) {
  const observed = await read(baseUrl, args);
  assert.equal(observed.exit, exit);
  const { message, ...result } = observed.json;
  assert.equal(typeof message, "string");
  assert.deepEqual(result, { format, status: "error", code });
}

// PERS-43: changing only the pre-redaction qualification changes the exact total, without leaking a partial app list.
test("foreground policy distinguishes four seconds from seven without publishing an anonymous or partial chart", async t => {
  const { baseUrl, state } = await setup(t);
  const start = "2026-11-16T00:00:04+08:00";
  state.events = [editor, windowEvent(start, 3, "exclude")];
  assert.deepEqual(await read(baseUrl), { exit: 0, json: { format, status: "ok", totalNs: 4_000_000_000,
    ...details, apps: [{ app: "Fixture Editor", durationNs: 4_000_000_000 }] } });
  state.events[1].data.screenActivityDisposition = "include-anonymous";
  assert.deepEqual(await read(baseUrl), { exit: 0, json: { format, status: "ok", totalNs: 7_000_000_000,
    appBreakdown: "unavailable" } });
  assert.deepEqual(state.reads, Array.from({ length: 2 }, () => [
    { path: "GET /api/0/buckets/" },
    { path: "POST /api/0/query/", body: { timeperiods: ["2026-11-15T16:00:00Z/2026-11-15T16:00:07Z"],
      query: [`events = query_bucket("${id}");\nRETURN = events;`] } },
  ]).flat());
});

// PERS-43: clip at Taipei boundaries, retain similar names, and union duplicate and overlapping classified intervals.
test("foreground policy clips and unions kept intervals, with no app decomposition when any kept interval is anonymous", async t => {
  const { baseUrl, state } = await setup(t);
  const helper = windowEvent("2026-11-15T23:59:59.5+08:00", 2, "include", { app: "loginwindow-helper", title: "loginwindow" });
  const browser = windowEvent("2026-11-16T00:00:01+08:00", 1.25, "include", { app: "Browser" });
  const outside = windowEvent("2026-11-16T00:00:07+08:00", 99, "unknown");
  const excluded = windowEvent("2026-11-16T00:00:02+08:00", 2, "exclude");
  state.events = [outside, helper, excluded, browser, helper];
  assert.deepEqual(await read(baseUrl), { exit: 0, json: { format, status: "ok", totalNs: 2_250_000_000,
    appBreakdown: "available", hasAppOverlap: true,
    apps: [{ app: "loginwindow-helper", durationNs: 1_500_000_000 }, { app: "Browser", durationNs: 1_250_000_000 }] } });
  const anonymous = windowEvent("2026-11-16T00:00:01.5+08:00", 8, "include-anonymous");
  state.events.push(anonymous, anonymous);
  assert.deepEqual(await read(baseUrl), { exit: 0, json: { format, status: "ok", totalNs: 7_000_000_000,
    appBreakdown: "unavailable" } });
});

// PERS-43: absence and a positively classified exclusion are different from an unreadable source.
test("foreground policy reports empty, all-excluded, and missing-source separately", async t => {
  const { baseUrl, state } = await setup(t);
  assert.deepEqual(await read(baseUrl), { exit: 0, json: { format, status: "empty", totalNs: 0, ...details } });
  state.events = [windowEvent(midnight, 2, "exclude")];
  assert.deepEqual(await read(baseUrl), { exit: 0, json: { format, status: "all-excluded", totalNs: 0, ...details } });
  state.buckets = {};
  state.reads = [];
  assert.deepEqual(await read(baseUrl), { exit: 0, json: { format, status: "missing-source" } });
  assert.deepEqual(state.reads, [{ path: "GET /api/0/buckets/" }]);
});

// PERS-43: a positive interval with legacy, unknown, or contradictory marked data invalidates the whole read.
test("foreground policy withholds the total for malformed and legacy event data without echoing it", async t => {
  const { baseUrl, state } = await setup(t);
  for (const disallowed of [
    { ...editor, data: { app: "Fixture Editor" } },
    { ...editor, data: { app: "" } },
    windowEvent(midnight, 1, "unknown"),
    windowEvent(midnight, 1, "keep"),
    windowEvent(midnight, 1, "include-anonymous", { screenActivityPolicy: "v2" }),
    windowEvent(midnight, 1, "include-anonymous", { app: "" }),
    windowEvent(midnight, 1, "exclude", { title: "FIXTURE_PRIVATE" }),
    windowEvent(midnight, 1, "include-anonymous", { bundleIdentifier: "FIXTURE_PRIVATE" }),
    windowEvent(midnight, 1, "include", { app: "Fixture Editor", url: { invalid: "FIXTURE_PRIVATE" } }),
    windowEvent(midnight, 1, "include", { app: " \tCOM.APPLE.LOGINWINDOW " }),
    windowEvent(midnight, 1, "include", { app: "" }),
    windowEvent(midnight, "1", "exclude"),
    windowEvent("invalid", 0, "exclude"),
    windowEvent("2026-11-16T00:01:00+08:00", -1, "exclude"),
  ]) {
    state.events = [editor, disallowed];
    await expectError(baseUrl, "INVALID_DATA");
  }
});

// PERS-43: keep the existing v1 arbitrary filter and refuse a different source or filter for the fixed policy.
test("foreground policy is opt-in and fixed to the matching local source and Taipei day", async t => {
  const { baseUrl, state } = await setup(t);
  state.events = [editor];
  await expectError(baseUrl, "VALIDATION_ERROR", 2, [...range, optIn, "--exclude-app", "Fixture Editor"]);
  await expectError(baseUrl, "VALIDATION_ERROR", 2, [...range, "--screen-activity-policy", "unexpected"]);
  await expectError(baseUrl, "VALIDATION_ERROR", 2, [...range, "--screen-activity-policy"]);
  await expectError(baseUrl, "VALIDATION_ERROR", 2,
    ["--start", "2026-11-16", "--end", "2026-11-17T01:00:00", "--timezone", "Asia/Taipei", optIn]);
  await expectError(baseUrl, "VALIDATION_ERROR", 2,
    ["--start", "2026-11-16", "--end", "2026-11-16T01:00:00", "--timezone", "UTC", optIn]);
  assert.deepEqual(state.reads, []);
  assert.deepEqual(await read(baseUrl, [...range, "--exclude-app", "Fixture Editor"]), { exit: 0, json: {
    format: "activitywatch-axi.foreground.v1", status: "all-excluded", totalNs: 0, apps: [], hasAppOverlap: false,
  } });
  const different = "aw-watcher-window_other-profile";
  state.buckets[different] = { ...bucket, id: different };
  await expectError(baseUrl, "AMBIGUOUS");
  delete state.buckets[id];
  await expectError(baseUrl, "INVALID_DATA");
  state.buckets = { [id]: { ...bucket, data: { "$aw.sync.origin": "fixture-remote" } } };
  state.reads = [];
  await expectError(baseUrl, "INVALID_DATA");
  assert.deepEqual(state.reads, [{ path: "GET /api/0/buckets/" }]);
});
