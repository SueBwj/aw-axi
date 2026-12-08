# SPDX-License-Identifier: MPL-2.0
import io
import json
import os
import re
import selectors
import stat
import subprocess
import sys
from contextlib import contextmanager
from datetime import datetime
from importlib.metadata import version
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Event, Thread
from urllib.request import ProxyHandler, build_opener

MIDNIGHT = datetime.fromisoformat("2026-11-15T16:00:00+00:00")
EPOCH_MS = int(MIDNIGHT.timestamp() * 1000)
BUCKET = "aw-watcher-window_fixture-mac"
FORMAT = "activitywatch-axi.foreground.v2"
FLAGS = ("--host", "fixture-mac", "--timezone", "Asia/Taipei")
BAD_METADATA = {"foreign-host": {"hostname": "foreign-mac"}, "wrong-type": {"type": "afkstatus"},
                "wrong-client": {"client": "different-watcher"}, "synced": {"data": {"$aw.sync.origin": None}}}


LEGACY_FALLBACK = {"no-chromium-window": "Fixture Browser", "no-display-name": "com.example.automation"}
RECOVERY_INPUT = {
    "recovery-bad-json": b'{"format":',
    "recovery-invalid-state": json.dumps({"format": "activitywatch-axi.screen-activity-store.v1", "host": "fixture-mac",
                                           "fromMs": EPOCH_MS, "throughMs": EPOCH_MS + 1000, "intervals": []}).encode(),
    "recovery-out-of-range": json.dumps({"format": "activitywatch-axi.screen-activity-store.v1", "host": "fixture-mac",
                                           "fromMs": -(2**63), "throughMs": -(2**63), "intervals": []}).encode(),
}


@contextmanager
def service(scenario):
    from aw_datastore import get_storage_methods
    from aw_server.server import AWFlask
    from werkzeug.serving import WSGIRequestHandler, make_server

    app = AWFlask("127.0.0.1", testing=True, storage_method=get_storage_methods()["peewee"])
    if scenario == "existing" or scenario in BAD_METADATA:
        occupant = {"type": "currentwindow", "hostname": "fixture-mac", "client": "aw-watcher-window"}
        occupant.update(BAD_METADATA.get(scenario, {}))
        with app.test_client() as client:
            assert client.post(f"/api/0/buckets/{BUCKET}", json=occupant, base_url="http://127.0.0.1").status_code == 200
    seen, release = Event(), Event()
    received = []
    failed = False

    def serve(environ, respond):
        nonlocal failed
        path = environ["PATH_INFO"]
        if path == "/fixture/seen":
            respond("204 No Content" if seen.wait(10) else "504 Gateway Timeout", [])
            return []
        if path == "/fixture/release":
            release.set()
            respond("204 No Content", [])
            return []
        if not path.endswith("/heartbeat"):
            return app(environ, respond)
        frame = environ["wsgi.input"].read(int(environ["CONTENT_LENGTH"]))
        environ["wsgi.input"] = io.BytesIO(frame)
        heartbeat = json.loads(frame)
        start = (datetime.fromisoformat(heartbeat["timestamp"].replace("Z", "+00:00")) - MIDNIGHT).total_seconds()
        received.append((start, heartbeat["data"]))
        if scenario == "quick" and start == -1:
            seen.set()
            if not release.wait(10):
                respond("504 Gateway Timeout", [])
                return []
        if scenario == "quick" and start == 7 and not failed:
            # Commit the ordinary heartbeat, then lose its acknowledgement.
            failed = True
            return app(environ, lambda status, headers, exc_info=None: respond(
                "503 Service Unavailable" if status.startswith("200 ") else status, headers, exc_info))
        return app(environ, respond)

    class Quiet(WSGIRequestHandler):
        def log_request(self, *args, **kwargs):
            pass

    with make_server("127.0.0.1", 0, serve, threaded=True, request_handler=Quiet) as server:
        assert server.server_port != 5600
        thread = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05})
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}", received
        finally:
            release.set()
            server.shutdown()
            thread.join()


def local_json(url):
    with build_opener(ProxyHandler({})).open(url, timeout=5) as response:
        return json.load(response)


def legacy_command(node, command, base, extra, start="2026-11-16", end="2026-11-16T00:00:07"):
    return cli(node, [*command, "--base-url", base, *FLAGS, "--start", start, "--end", end, *extra])


def cli(node, args):
    bin_path = Path(__file__).resolve().parents[1] / "bin/aw-axi.js"
    completed = subprocess.run([node, str(bin_path), *args], capture_output=True, text=True, timeout=12,
                               env={**os.environ, "COLUMNS": "100"})
    assert not completed.stderr and "FIXTURE_PRIVATE" not in completed.stdout
    return completed.returncode, completed.stdout


def read_cli(node, options, start="2026-11-16", end="2026-11-16T00:00:07"):
    exit_code, stdout = cli(node, ["foreground", *FLAGS, *options, "--start", start, "--end", end])
    return exit_code, json.loads(stdout)


def check_legacy_readers(node, base, rules_path, confirmed_private=False):
    code, tui = legacy_command(node, ["--tui", "--once"], base, ["--now", "2026-11-16T00:00:07+08:00"])
    assert code == 0 and re.search(r"foreground union\s+7s", tui), tui
    rules = {"format": "activitywatch-axi.rules.v1", "coverage": "complete", "active_set_ids": ["default"], "classes": [],
             "category_sets": [{"id": "default", "categories": [{"name": ["Writing"],
                 "rule": {"type": "regex", "regex": "^Notes$"}}]}]}
    rules_path.write_text(json.dumps(rules))
    code, uncategorized = legacy_command(node, ["uncategorized"], base, ["--rules", str(rules_path)])
    if confirmed_private:
        assert code == 0 and "(empty),3" in uncategorized, uncategorized
        print("Legacy positive private interval: v1 unavailable; TUI 7s; uncategorized empty app 3s")
    else:
        assert code == 0 and "Fixture Editor,7" in uncategorized and "(empty)" not in uncategorized, uncategorized
        print("Legacy TUI foreground union: 7s; uncategorized: Fixture Editor,7")


def v2_options(store):
    return ("--screen-activity-policy", "v1", "--screen-activity-store", str(store))


@contextmanager
def running_fixture(binary, base, scenario, store):
    proc = subprocess.Popen([binary, base, scenario, str(store)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, env={**os.environ, "LOG_LEVEL": "DEBUG"})
    try:
        if scenario in BAD_METADATA:
            stdout, stderr = proc.communicate(timeout=15)
            assert proc.returncode == 1 and b"refused an existing bucket" in stdout, stderr.decode()
            yield stdout
            return
        output = b""
        with selectors.DefaultSelector() as selector:
            selector.register(proc.stdout, selectors.EVENT_READ)
            while b"READY\n" not in output:
                assert selector.select(timeout=15), "fixture failed to become ready"
                chunk = os.read(proc.stdout.fileno(), 8192)
                if not chunk:
                    stderr = proc.stderr.read().decode()
                    raise AssertionError(f"fixture stopped before ready: {stderr}")
                output += chunk
        assert b"FIXTURE_PRIVATE" not in output and b"Fixture Editor" not in output
        yield output
        proc.stdin.close()
        proc.wait(timeout=10)
        assert proc.returncode == 0 and not proc.stderr.read()
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        for stream in (proc.stdin, proc.stdout, proc.stderr):
            stream.close()


def check_start_refused(binary, base, store, received, message):
    count = len(received)
    child = subprocess.run([binary, base, "existing", str(store)], capture_output=True, text=True, timeout=12)
    assert child.returncode == 1 and message in child.stdout, child.stderr
    assert len(received) == count


@contextmanager
def grant_fixture_acl(path, privileges):
    assert os.getuid() == path.stat().st_uid
    subprocess.run(["/bin/chmod", "+a", f"everyone allow {privileges}", str(path)], check=True, capture_output=True)
    try:
        yield
    finally:
        subprocess.run(["/bin/chmod", "-N", str(path)], check=True, capture_output=True)


def check(scenario, watcher, node, store):
    snapshot_path = store / "state.json"
    recovery = RECOVERY_INPUT.get(scenario)
    fallback = LEGACY_FALLBACK.get(scenario)
    if recovery is not None:
        store.mkdir(mode=0o700)
        fd = os.open(snapshot_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        with os.fdopen(fd, "wb") as state:
            state.write(recovery)
    with service(scenario) as (base, received):
        # The packaged release stamps a product label; the fixed archive supplies the API implementation.
        info = local_json(f"{base}/api/0/info")
        assert version("aw-server") == "0.14.0" and info["version"] == "v0.13.2" and info["testing"] is True
        with running_fixture(watcher, base, scenario, store) as output:
            if scenario in BAD_METADATA:
                assert not received and not local_json(f"{base}/api/0/buckets/{BUCKET}/events")
                print(f"Existing bucket refused before heartbeat: {scenario}")
                return
            assert set(local_json(f"{base}/api/0/buckets/")) == {BUCKET}
            for _, event in received:
                assert event in ({"app": "Fixture Editor", "title": "excluded"}, {"app": "Fixture Editor", "title": ""},
                                 {"app": "", "title": ""}, {"app": fallback, "title": ""})
            baseline_exit, baseline = read_cli(node, ("--base-url", base, "--exclude-app", "Unrelated legacy filter"))
            if scenario == "anonymous":
                assert baseline_exit == 1 and baseline["code"] == "INVALID_DATA" and "totalNs" not in baseline
                old_events = local_json(f"{base}/api/0/buckets/{BUCKET}/events")
                assert any(event["duration"] == 3 and event["data"] == {"app": "", "title": ""} for event in old_events)
            else:
                editor_end = 7 if fallback is None else 3.999  # The old sender closes a changed payload 1 ms before the switch.
                apps = [{"app": "Fixture Editor", "durationNs": round(editor_end * 1_000_000_000)}]
                if fallback is not None:
                    apps.append({"app": fallback, "durationNs": 3_000_000_000})
                    old_editor = {"app": "Fixture Editor", "title": "excluded"}
                    old_fallback = {"app": fallback, "title": ""}
                    assert received == [(-1, old_editor), (editor_end, old_editor), (4, old_fallback), (7, old_fallback)], received
                assert baseline_exit == 0 and baseline == {"format": "activitywatch-axi.foreground.v1", "status": "ok",
                    "totalNs": sum(app["durationNs"] for app in apps), "apps": apps, "hasAppOverlap": False}, baseline
            if scenario in {"exclude", "anonymous", "mode-unavailable"}:
                check_legacy_readers(node, base, store.parent / "rules.json", confirmed_private=scenario == "anonymous")
            assert stat.S_IMODE(store.stat().st_mode) == 0o700
            if scenario in {"failure-expiry", "empty", "first-unknown"}:
                assert not snapshot_path.exists()
                snapshot = {"intervals": []}
            elif recovery is not None:
                assert snapshot_path.read_bytes() == recovery
                assert [at for at, _ in received] == [-1, 7]
                snapshot = {"intervals": []}
            else:
                assert stat.S_IMODE(snapshot_path.stat().st_mode) == 0o600
                snapshot = json.loads(snapshot_path.read_bytes())
            assert sum(item.stat().st_size for item in store.iterdir() if item.is_file()) <= 16 * 1024 * 1024
            frames = [((part["startMs"] - EPOCH_MS) / 1000, (part["endMs"] - EPOCH_MS) / 1000, part["window"]["disposition"])
                      for part in snapshot["intervals"]]
            for part in snapshot["intervals"]:
                fields = part["window"]
                if scenario == "io-pressure" and part["startMs"] == EPOCH_MS + 1000:
                    assert fields["disposition"] == "include" and len(fields["app"]) == 7 * 1024 * 1024 + 32
                    continue
                assert fields == ({"disposition": "include", "app": "Fixture Editor"} if fields["disposition"] == "include"
                                  else {"disposition": fields["disposition"]})
            if scenario == "quick":
                assert frames == [(-1, 2, "include"), (2, 2.25, "exclude"), (2.25, 4, "include"), (4, 7, "exclude")]
                assert [at for at, _ in received] == [-1, 7, 7] and b"retrying" in output
            elif scenario == "gap":
                assert frames == [(-1, 1, "include"), (1, 35, "unknown"), (35, 40, "include"), (40, 72, "unknown")]
            elif scenario.startswith("long-"):
                disposition = {"exclude": "exclude", "anonymous": "include-anonymous", "unknown": "unknown"}[scenario[5:]]
                assert frames == [(-86400, 7, disposition)]
                _, past = read_cli(node, v2_options(store), start="2026-11-14", end="2026-11-15")
                assert past["code"] == "INCOMPLETE"
            if scenario == "io-pressure":
                assert 7 * 1024 * 1024 < snapshot_path.stat().st_size <= 8 * 1024 * 1024
                assert b"Legacy sender finished during blocked private write" in output and [at for at, _ in received] == [-1, 7]
                assert frames == [(-1, 1, "include"), (1, 4, "include"), (4, 4.25, "exclude"), (4.25, 7, "include")]
            exit_code, result = read_cli(node, v2_options(store), end=("2026-11-16T00:00:01" if scenario == "io-pressure"
                                                                      else "2026-11-16T00:00:07"))
            if scenario in {"unknown", "gap", "long-unknown", "capacity", "failure", "failure-expiry", "partial", "first-unknown"} or recovery is not None:
                assert exit_code == 1 and result["status"] == "error"
                assert result["code"] == ("INVALID_DATA" if scenario in {"unknown", "gap", "long-unknown"} else "INCOMPLETE")
                assert not {"totalNs", "apps", "appBreakdown"} & result.keys()
            elif scenario in {"anonymous", "mode-unavailable", "long-anonymous"} or fallback is not None:
                assert exit_code == 0 and result == {"format": FORMAT, "status": "ok", "totalNs": 7_000_000_000,
                                                      "appBreakdown": "unavailable"}, result
            elif scenario in {"empty", "long-exclude"}:
                expected_status = "empty" if scenario == "empty" else "all-excluded"
                assert exit_code == 0 and result == {"format": FORMAT, "status": expected_status, "totalNs": 0,
                    "apps": [], "appBreakdown": "available", "hasAppOverlap": False}
            else:
                total = {"quick": 3_750_000_000, "io-pressure": 1_000_000_000}.get(scenario, 4_000_000_000)
                assert exit_code == 0 and result == {"format": FORMAT, "status": "ok", "totalNs": total,
                    "apps": [{"app": "Fixture Editor", "durationNs": total}], "appBreakdown": "available", "hasAppOverlap": False}
            if recovery is not None:
                assert b"stopped accepting observations" in output and snapshot_path.read_bytes() == recovery
                print("Invalid private snapshot preserved byte-for-byte while the legacy bucket received both heartbeats")
            if scenario in {"empty", "first-unknown"}:
                assert not snapshot_path.exists(), "The first refresh must not write a zero-width snapshot"
                end = "2026-11-16T00:00:01" if scenario == "first-unknown" else "2026-11-16T00:00:07"
                second_exit, second = read_cli(node, v2_options(store), end=end)
                assert second_exit == 1 and "totalNs" not in second, second
                assert second["code"] == ("INVALID_DATA" if scenario == "first-unknown" else "INCOMPLETE"), second
                after = json.loads(snapshot_path.read_bytes())
                first_ms = EPOCH_MS if scenario == "first-unknown" else EPOCH_MS + 4000
                assert (after["fromMs"], after["throughMs"]) == (first_ms, first_ms + 1000)
                print(f"Production refresh: first read {result['status']}; second read {second['code']}")
            if fallback is not None:
                assert read_cli(node, v2_options(store), end="2026-11-16T00:00:08") == (0, {
                    "format": FORMAT, "status": "ok", "totalNs": 8_000_000_000, "appBreakdown": "unavailable"})
                after = snapshot_path.read_bytes()
                assert fallback.encode() not in after
                assert json.loads(after)["intervals"] == [
                    {"startMs": EPOCH_MS - 1000, "endMs": EPOCH_MS + 4000,
                     "window": {"app": "Fixture Editor", "disposition": "include"}},
                    {"startMs": EPOCH_MS + 4000, "endMs": EPOCH_MS + 8000,
                     "window": {"disposition": "include-anonymous"}},
                ]
                print("Legacy fallback preserved; both classification entry points produced anonymous intervals")
            if scenario == "on-read":
                assert snapshot["throughMs"] == EPOCH_MS + 4000
                assert json.loads(snapshot_path.read_bytes())["throughMs"] == EPOCH_MS + 7000
                assert read_cli(node, v2_options(store), end="2026-11-16T00:00:08") == (0, {
                    "format": FORMAT, "status": "ok", "totalNs": 5_000_000_000, "appBreakdown": "unavailable"})
                before = snapshot_path.stat().st_ino
                assert read_cli(node, v2_options(store)) == (exit_code, result)
                assert snapshot_path.stat().st_ino == before and [at for at, _ in received] == [-1, 7]
                print("Socket refresh classifies without reading a tab or writing legacy heartbeats; repeat reuses saved bytes")
            if scenario in {"failure", "failure-expiry", "capacity"}:
                assert b"stopped accepting observations" in output
                old_exit, old = read_cli(node, v2_options(store), end="2026-11-16T00:00:01")
                assert old_exit == 1 and old["code"] == "INCOMPLETE" and "totalNs" not in old
            if scenario == "existing":
                check_start_refused(watcher, base, store, received, "already owns the private store")
                for target, rights in ((store, "list,search"), (snapshot_path, "read"), (store / "s", "read")):
                    with grant_fixture_acl(target, rights):
                        status, bad = read_cli(node, v2_options(store))
                        assert status == 1 and "totalNs" not in bad
                assert read_cli(node, v2_options(store)) == (exit_code, result)
                print("Active ACL grants refused on directory, snapshot and endpoint; duplicate wrote no heartbeat")
            print(json.dumps({"scenario": scenario, "legacyTotalNs": baseline.get("totalNs"), "privateIntervals": frames,
                              "cliExit": exit_code, "cli": result}, sort_keys=True))
        if recovery is not None:
            assert snapshot_path.read_bytes() == recovery
        if scenario == "existing":
            with grant_fixture_acl(store, "list,search"):
                check_start_refused(watcher, base, store, received, "could not start safely")
            with grant_fixture_acl(snapshot_path, "read"):
                check_start_refused(watcher, base, store, received, "could not start safely")
            with grant_fixture_acl(store.parent, "list,search,directory_inherit"):
                check_start_refused(watcher, base, store.parent / "h", received, "could not start safely")
            print("Startup and recovery refused explicit and inherited ACLs without legacy writes")
        if scenario == "exclude":
            exit_code, stopped = read_cli(node, v2_options(store))
            assert "totalNs" not in stopped and (stopped["status"] == "missing-source" or exit_code == 1)


if __name__ == "__main__":
    watcher, node = map(os.path.abspath, sys.argv[1:3])
    cases = sys.argv[4:] or ("exclude", "anonymous", "mode-unavailable", *LEGACY_FALLBACK, "unknown", "empty", "first-unknown",
                            *RECOVERY_INPUT, "quick", "gap", "long-exclude",
                            "long-anonymous", "long-unknown", "capacity", "failure", "failure-expiry", "io-pressure", "partial",
                            "on-read", "existing", *BAD_METADATA)
    for case in cases:
        with TemporaryDirectory(prefix="i-", dir=sys.argv[3]) as scratch:
            os.environ.update(HOME=scratch, AW_PROFILE="screen-activity-fixture", AWAXI_REFUSE_5600="1",
                              XDG_DATA_HOME=scratch, XDG_CONFIG_HOME=scratch, XDG_CACHE_HOME=scratch)
            check(case, watcher, node, Path(scratch) / "d")
