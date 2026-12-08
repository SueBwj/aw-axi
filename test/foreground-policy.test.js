import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { once } from "node:events";
import { chmod, mkdtemp, rm, symlink } from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const exec = promisify(execFile);
const bin = fileURLToPath(new URL("../bin/aw-axi.js", import.meta.url));
const host = "fixture-mac";
const range = ["--start", "2026-11-16", "--end", "2026-11-16T00:00:07", "--timezone", "Asia/Taipei"];
const optIn = "--screen-activity-policy=v1";
const format = "activitywatch-axi.foreground.v2";
const details = { appBreakdown: "available", apps: [], hasAppOverlap: false };
const midnight = Date.parse("2026-11-16T00:00:00+08:00");

function interval(start, end, disposition, data = {}) {
  return { startMs: midnight + start, endMs: midnight + end, window: { disposition, ...data } };
}

const editor = interval(0, 4000, "include", { app: "Fixture Editor" });

async function setup(t) {
  const directory = await mkdtemp(path.join(tmpdir(), "aw-v2-"));
  const snapshot = { format: "activitywatch-axi.screen-activity-store.v1", host,
    fromMs: midnight, throughMs: midnight + 7000, intervals: [] };
  const state = { snapshot, connections: 0 };
  const server = createServer(socket => {
    state.connections++;
    socket.end(JSON.stringify(state.snapshot));
  });
  server.listen(path.join(directory, "s"));
  await once(server, "listening");
  t.after(async () => {
    if (server.listening) await new Promise(resolve => server.close(resolve));
    await rm(directory, { recursive: true, force: true });
  });
  return { state, directory, server };
}

async function read(directory, args = [...range, optIn]) {
  const { stdout, stderr, code = 0 } = await exec(process.execPath,
    [bin, "foreground", "--host", host, "--screen-activity-store", directory, ...args], { timeout: 12000 }).catch(error => {
    if (typeof error.code !== "number") throw error;
    return error;
  });
  assert.equal(stderr, "");
  assert.doesNotMatch(stdout, /FIXTURE_PRIVATE|example\.test/);
  return { exit: code, json: JSON.parse(stdout) };
}

async function expectError(directory, code, exit = 1, args) {
  const observed = await read(directory, args);
  assert.equal(observed.exit, exit);
  const { message, ...result } = observed.json;
  assert.equal(typeof message, "string");
  assert.deepEqual(result, { format, status: "error", code });
}

// PERS-43: changing only the pre-redaction qualification changes the total without exposing a partial app chart.
test("foreground policy distinguishes four seconds from seven without publishing an anonymous or partial chart", async t => {
  const { directory, state } = await setup(t);
  state.snapshot.intervals = [editor, interval(4000, 7000, "exclude")];
  assert.deepEqual(await read(directory), { exit: 0, json: { format, status: "ok", totalNs: 4_000_000_000,
    ...details, apps: [{ app: "Fixture Editor", durationNs: 4_000_000_000 }] } });
  state.snapshot.intervals[1].window.disposition = "include-anonymous";
  assert.deepEqual(await read(directory), { exit: 0, json: { format, status: "ok", totalNs: 7_000_000_000,
    appBreakdown: "unavailable" } });
});

// PERS-43: clip at Taipei boundaries, retain similar names, and union duplicate and overlapping classified intervals.
test("foreground policy clips and unions kept intervals", async t => {
  const { directory, state } = await setup(t);
  const helper = interval(-500, 1500, "include", { app: "loginwindow-helper" });
  const browser = interval(1000, 2250, "include", { app: "Browser" });
  const outside = interval(7000, 8000, "unknown");
  state.snapshot.fromMs = midnight - 500;
  state.snapshot.throughMs = midnight + 8000;
  state.snapshot.intervals = [outside, helper, interval(2250, 7000, "exclude"), browser, helper];
  assert.deepEqual(await read(directory), { exit: 0, json: { format, status: "ok", totalNs: 2_250_000_000,
    appBreakdown: "available", hasAppOverlap: true,
    apps: [{ app: "loginwindow-helper", durationNs: 1_500_000_000 }, { app: "Browser", durationNs: 1_250_000_000 }] } });
  const anonymous = interval(1500, 7500, "include-anonymous");
  state.snapshot.intervals = [outside, helper, browser, anonymous, anonymous];
  assert.deepEqual(await read(directory), { exit: 0, json: { format, status: "ok", totalNs: 7_000_000_000,
    appBreakdown: "unavailable" } });
});

// PERS-43: absence and a positively classified exclusion are distinct from a stopped or missing source.
test("foreground policy reports empty, all-excluded, and missing-source separately", async t => {
  const { directory, state, server } = await setup(t);
  const fullSnapshot = state.snapshot;
  state.snapshot = { format: fullSnapshot.format, host, status: "empty" };
  assert.deepEqual(await read(directory), { exit: 0, json: { format, status: "empty", totalNs: 0, ...details } });
  state.snapshot = fullSnapshot;
  state.snapshot.intervals = [interval(0, 7000, "exclude"), interval(0, 7000, "exclude")];
  assert.deepEqual(await read(directory), { exit: 0, json: { format, status: "all-excluded", totalNs: 0, ...details } });
  await new Promise(resolve => server.close(resolve));
  assert.deepEqual(await read(directory), { exit: 0, json: { format, status: "missing-source" } });
});

// PERS-43: a positive interval with unknown, legacy, or conflicting data invalidates the whole calculation.
test("foreground policy withholds the total for invalid data and holes", async t => {
  const { directory, state } = await setup(t);
  for (const bad of [
    interval(4000, 7000, "unknown"), interval(4000, 7000, "keep"),
    interval(4000, 7000, "include-anonymous", { app: "" }),
    interval(4000, 7000, "exclude", { title: "FIXTURE_PRIVATE" }),
    interval(4000, 7000, "include-anonymous", { bundleIdentifier: "FIXTURE_PRIVATE" }),
    interval(4000, 7000, "include", { app: "Other", url: "https://example.test/private" }),
    interval(4000, 7000, "include", { app: " \tCOM.APPLE.LOGINWINDOW " }),
    interval(4000, 7000, "include", { app: "" }),
    interval(4000, 7000, undefined, { app: "Legacy" }),
    interval(7000, 7000, "exclude"), interval(4500, 4000, "exclude"),
  ]) {
    state.snapshot.intervals = [editor, bad];
    await expectError(directory, "INVALID_DATA");
  }
  state.snapshot.intervals = [editor, interval(3000, 7000, "exclude")];
  await expectError(directory, "INVALID_DATA");
  state.snapshot.intervals = [editor, interval(3000, 7000, "include-anonymous"), interval(6000, 7000, "exclude")];
  await expectError(directory, "INVALID_DATA");
  state.snapshot.intervals = [editor];
  await expectError(directory, "INCOMPLETE");
  state.snapshot.intervals = [];
  await expectError(directory, "INCOMPLETE");
  state.snapshot = { ...state.snapshot, status: "empty" };
  await expectError(directory, "INVALID_DATA");
  state.snapshot = { status: "unavailable" };
  await expectError(directory, "INCOMPLETE");
});

// PERS-47: only the explicitly approved private local source may return v2 data, without a fallback to ActivityWatch.
test("foreground policy refuses other arguments, sources and days before disclosing data", async t => {
  const { directory, state } = await setup(t);
  await expectError(directory, "VALIDATION_ERROR", 2, [...range, optIn, "--exclude-app", "Fixture Editor"]);
  await expectError(directory, "VALIDATION_ERROR", 2, [...range, optIn, "--base-url", "http://127.0.0.1:5600"]);
  await expectError(directory, "VALIDATION_ERROR", 2, [...range, "--screen-activity-policy", "unexpected"]);
  await expectError(directory, "VALIDATION_ERROR", 2, [...range, "--screen-activity-policy"]);
  await expectError(directory, "VALIDATION_ERROR", 2,
    ["--start", "2026-11-16", "--end", "2026-11-17T01:00:00", "--timezone", "Asia/Taipei", optIn]);
  await expectError(directory, "VALIDATION_ERROR", 2,
    ["--start", "2026-11-16", "--end", "2026-11-16T01:00:00", "--timezone", "UTC", optIn]);
  await chmod(directory, 0o755);
  await expectError(directory, "INVALID_DATA");
  await chmod(directory, 0o700);
  const link = path.join(directory, "alias");
  await symlink(directory, link);
  await expectError(link, "INVALID_DATA");
  assert.equal(state.connections, 0);
  state.snapshot.host = "foreign-mac";
  await expectError(directory, "INVALID_DATA");
  state.snapshot.host = host;
  state.snapshot.format += ".future";
  await expectError(directory, "INVALID_DATA");
});
