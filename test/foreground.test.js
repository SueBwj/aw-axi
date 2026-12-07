import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { once } from "node:events";
import { createServer } from "node:http";
import test from "node:test";
import { fileURLToPath } from "node:url";

const bin = fileURLToPath(new URL("../bin/aw-axi.js", import.meta.url));
const format = "activitywatch-axi.foreground.v1";
const host = "fixture-mac";
const windowId = `aw-watcher-window_${host}`;
const bucket = (id, type = "currentwindow", hostname = host) => ({ id, type, hostname });
const windowBuckets = { [windowId]: bucket(windowId) };
const range = ["--start", "2026-11-16T00:00:00", "--end", "2026-11-16T00:00:12.000000001", "--timezone", "Asia/Taipei"];
const exclude = ["--exclude-app", "loginwindow", "--exclude-app=loginwindow.app", "--exclude-app", "COM.APPLE.LOGINWINDOW "];

async function run(baseUrl, args = [...range, ...exclude], env = {}) {
  const result = await new Promise((resolve, reject) => {
    execFile(process.execPath, [bin, "foreground", "--base-url", baseUrl, "--host", host, ...args], {
      env: { ...process.env, AWAXI_REFUSE_5600: "1", ...env },
      timeout: 12000,
    }, (error, stdout, stderr) => {
      if (error && typeof error.code !== "number") return reject(error);
      resolve({ exit: error?.code ?? 0, stdout, stderr });
    });
  });
  assert.equal(result.stderr, "");
  return { exit: result.exit, json: JSON.parse(result.stdout) };
}

async function fixture(t) {
  const state = { buckets: windowBuckets, events: [], requests: [] };
  const server = createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const raw = Buffer.concat(chunks).toString();
    const path = `${req.method} ${req.url}`;
    state.requests.push({ path, ...(raw ? { body: JSON.parse(raw) } : {}) });
    res.setHeader("content-type", "application/json");
    if (path === "GET /api/0/buckets/") return res.end(JSON.stringify(state.buckets));
    if (path === "POST /api/0/query/") {
      if (state.queryReply) return state.queryReply(res);
      return res.end(JSON.stringify([state.events]));
    }
    res.writeHead(405).end();
  });
  server.on("connect", (req, socket) => {
    state.requests.push({ path: `CONNECT ${req.url}` });
    socket.end("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n");
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const port = server.address().port;
  assert.notEqual(port, 5600);
  const baseUrl = `http://127.0.0.1:${port}`;
  const close = () => new Promise((resolve, reject) => {
    if (!server.listening) return resolve();
    server.close(error => error ? reject(error) : resolve());
    server.closeAllConnections();
  });
  t.after(close);
  return { state, baseUrl, close };
}

let nextId = 731;
function event(clock, duration, app, title = "PRIVATE_WINDOW_TITLE") {
  const date = clock.startsWith("23:") ? "2026-11-15" : "2026-11-16";
  return { id: nextId++, timestamp: `${date}T${clock}+08:00`, duration,
    data: { app, title, url: "https://example.test/private-document", collection: "PRIVATE_EVENT_DATA" } };
}

function row(app, durationNs) {
  return { app, durationNs };
}

async function expectError(baseUrl, code, exit = 1, args) {
  const response = await run(baseUrl, args);
  assert.equal(response.exit, exit);
  const { message, ...envelope } = response.json;
  assert.deepEqual(envelope, { format, status: "error", code });
  assert.equal(typeof message, "string");
  assert.doesNotMatch(message, /PRIVATE_|private-document/);
}

// The approved Screen activity filter applies to intervals before aggregation, using app identifiers, not titles.
test("foreground clips the Taipei range, excludes exact aliases, and returns only the complete reranked aggregates", async t => {
  const { state, baseUrl } = await fixture(t);
  const other = "aw-watcher-window_other-mac";
  const web = `aw-watcher-web_${host}`;
  state.buckets = { ...windowBuckets, [other]: bucket(other, "currentwindow", "other-mac"), [web]: bucket(web, "web.tab.current") };
  state.events = [
    event("00:00:07", 1, " \tLOGINWINDOW.APP "),
    event("23:59:59.500", 1.9, "Editor"),
    event("00:00:00.200", 1, "Editor"),
    event("00:00:00", 8, "  LOGINWINDOW "),
    event("00:00:01.400", 1.4, "Browser", "loginwindow"),
    event("00:00:02.800", 1.2, "loginwindow-helper"),
    event("00:00:04", 1, "com.apple.loginwindow.extras"),
    event("00:00:05", 1, "Terminal"),
    event("00:00:06", 1, "Mail"),
    event("00:00:08", 1, "Com.Apple.LoginWindow"),
    event("00:00:11", 2, "Calendar"),
    event("00:00:12.000000001", 60, "Outside the right boundary"),
    event("23:59:58", 2, undefined),
  ];
  assert.deepEqual(await run(baseUrl), { exit: 0, json: {
    format, status: "ok", totalNs: 8_000_000_001, hasAppOverlap: false,
    apps: [row("Browser", 1_400_000_000), row("Editor", 1_400_000_000), row("loginwindow-helper", 1_200_000_000),
      row("Calendar", 1_000_000_001), row("Mail", 1_000_000_000), row("Terminal", 1_000_000_000), row("com.apple.loginwindow.extras", 1_000_000_000)],
  } });
  assert.deepEqual(state.requests, [
    { path: "GET /api/0/buckets/" },
    { path: "POST /api/0/query/", body: {
      timeperiods: ["2026-11-15T16:00:00Z/2026-11-15T16:00:12.000000001Z"],
      query: ['events = query_bucket("aw-watcher-window_fixture-mac");\nRETURN = events;'],
    } },
  ]);
});

// Composition charts need to detect even a positive overlap too small for the display to show.
test("foreground flags a one-nanosecond overlap that remains after exclusion", async t => {
  const { state, baseUrl } = await fixture(t);
  state.events = [event("00:00:00", 1.4, "Editor"), event("00:00:01.399999999", 1.4, "Browser"),
    event("00:00:00", 10, "loginwindow")];
  assert.deepEqual(await run(baseUrl), { exit: 0, json: {
    format, status: "ok", totalNs: 2_799_999_999, hasAppOverlap: true,
    apps: [row("Browser", 1_400_000_000), row("Editor", 1_400_000_000)],
  } });
});

// The panel must clear its value after full exclusion, not mistake a missing source for zero.
test("foreground distinguishes empty, all-excluded and missing-source results", async t => {
  const { state, baseUrl } = await fixture(t);
  assert.deepEqual(await run(baseUrl), { exit: 0, json: { format, status: "empty", totalNs: 0, apps: [], hasAppOverlap: false } });
  state.events = [event("00:00:00", 10, "LoginWindow.app")];
  assert.deepEqual(await run(baseUrl, range), { exit: 0, json: {
    format, status: "ok", totalNs: 10_000_000_000, apps: [row("LoginWindow.app", 10_000_000_000)], hasAppOverlap: false,
  } });
  assert.deepEqual(await run(baseUrl), { exit: 0, json: { format, status: "all-excluded", totalNs: 0, apps: [], hasAppOverlap: false } });
  const other = "aw-watcher-window_other-mac";
  state.buckets = { [other]: bucket(other, "currentwindow", "other-mac") };
  state.requests.length = 0;
  assert.deepEqual(await run(baseUrl), { exit: 0, json: { format, status: "missing-source" } });
  assert.deepEqual(state.requests, [{ path: "GET /api/0/buckets/" }]);
});

// The approved source boundary must not combine ambiguous buckets or report unverified totals.
test("foreground refuses ambiguous, invalid or incomplete readings without emitting server payloads", async t => {
  const { state, baseUrl } = await fixture(t);
  const secondId = `aw-watcher-window-alt_${host}`;
  state.buckets = { ...windowBuckets, [secondId]: bucket(secondId) };
  await expectError(baseUrl, "AMBIGUOUS");
  assert.deepEqual(state.requests, [{ path: "GET /api/0/buckets/" }]);
  state.buckets = { [windowId]: { id: windowId, type: "currentwindow" } };
  await expectError(baseUrl, "INVALID_DATA");
  state.buckets = windowBuckets;
  for (const invalid of [
    { ...event("00:00:00", 10, "Editor"), timestamp: "2026-02-29T00:00:00+08:00" },
    event("00:00:00", -1, "loginwindow"),
    event("00:00:00", "1.25", "Editor"),
    event("00:00:00", 10, "  "),
  ]) {
    state.events = [event("00:00:00", 1, "PRIVATE_APP"), invalid];
    await expectError(baseUrl, "INVALID_DATA");
  }
  state.events = Array.from({ length: 10000 }, () => event("00:00:00", 10, "Editor"));
  await expectError(baseUrl, "INCOMPLETE");
  state.queryReply = res => res.end("[[],[]]");
  await expectError(baseUrl, "INVALID_DATA");
  state.queryReply = res => res.end("PRIVATE_MALFORMED_BODY");
  await expectError(baseUrl, "INVALID_DATA");
  state.queryReply = res => res.writeHead(503).end('{"message":"PRIVATE_SERVER_ERROR"}');
  await expectError(baseUrl, "SERVER");
  state.queryReply = res => res.writeHead(307, { location: "/private-document" }).end();
  state.requests.length = 0;
  await expectError(baseUrl, "REDIRECT");
  assert.deepEqual(state.requests.map(request => request.path), ["GET /api/0/buckets/", "POST /api/0/query/"]);
});

// A zero-width window at midnight and nonlocal endpoints are refused before any ActivityWatch queries.
test("foreground requires a positive explicit range and a loopback endpoint", async t => {
  const { state, baseUrl } = await fixture(t);
  await expectError(baseUrl, "VALIDATION_ERROR", 2, ["--start", "2026-11-16", "--end", "2026-11-16", "--timezone", "Asia/Taipei"]);
  await expectError(baseUrl, "VALIDATION_ERROR", 2, [...range, "--exclude-app= "]);
  await expectError(baseUrl, "VALIDATION_ERROR", 2, []);
  await expectError("http://activity.example.test:57500", "VALIDATION_ERROR", 2);
  assert.deepEqual(state.requests, []);
});

// The approved loopback-only read must bypass the proxy even if Node uses one for other requests.
test("foreground connects directly to ActivityWatch despite an environment proxy", async t => {
  const target = await fixture(t);
  const proxy = await fixture(t);
  const env = {
    NODE_USE_ENV_PROXY: "1", HTTP_PROXY: proxy.baseUrl, http_proxy: proxy.baseUrl,
    HTTPS_PROXY: proxy.baseUrl, https_proxy: proxy.baseUrl, NO_PROXY: "", no_proxy: "",
  };
  assert.deepEqual(await run(target.baseUrl, undefined, env), {
    exit: 0, json: { format, status: "empty", totalNs: 0, apps: [], hasAppOverlap: false },
  });
  assert.deepEqual(target.state.requests.map(request => request.path), ["GET /api/0/buckets/", "POST /api/0/query/"]);
  assert.deepEqual(proxy.state.requests, []);
});

// Missing window data is a separate state from an interrupted read.
test("foreground distinguishes a timed-out query from a disconnected service", async t => {
  const { state, baseUrl, close } = await fixture(t);
  state.queryReply = res => res.writeHead(200).write("[");
  await expectError(baseUrl, "TIMEOUT");
  assert.deepEqual(state.requests.map(request => request.path), ["GET /api/0/buckets/", "POST /api/0/query/"]);
  await close();
  await expectError(baseUrl, "DISCONNECTED");
});
