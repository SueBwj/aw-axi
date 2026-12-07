# SPDX-License-Identifier: MPL-2.0
import io
import json
import os
from contextlib import contextmanager
from datetime import datetime
from importlib.metadata import version
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Event, Thread
from urllib.request import ProxyHandler, build_opener


MIDNIGHT = datetime.fromisoformat("2026-11-15T16:00:00+00:00")
BUCKET = "aw-watcher-window_fixture-mac"
FORMAT = "activitywatch-axi.foreground.v2"
FLAGS = ("--host", "fixture-mac", "--timezone", "Asia/Taipei", "--screen-activity-policy", "v1")
MARKER = {"screenActivityPolicy", "screenActivityDisposition"}


def offset(timestamp):
    return (datetime.fromisoformat(timestamp.replace("Z", "+00:00")) - MIDNIGHT).total_seconds()


@contextmanager
def service(scenario):
    from aw_server.server import AWFlask
    from werkzeug.serving import WSGIRequestHandler, make_server

    app = AWFlask("127.0.0.1", testing=True)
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
        incoming = json.loads(frame)
        start = offset(incoming["timestamp"])
        disposition = incoming["data"]["screenActivityDisposition"]
        received.append((start, disposition, incoming["data"]))
        if scenario == "quick" and start == -1:
            seen.set()
            if not release.wait(10):
                respond("504 Gateway Timeout", [])
                return []
        if scenario == "quick" and start == 2 and disposition == "exclude" and not failed:
            # Commit to the real API, then lose the acknowledgement for this one transition.
            failed = True
            return app(environ, lambda status, headers, exc_info=None: respond(
                "503 Service Unavailable" if status.startswith("200 ") else status, headers, exc_info))
        return app(environ, respond)

    class Quiet(WSGIRequestHandler):
        def log_request(self, *args, **kwargs):
            pass

    with make_server("127.0.0.1", 0, serve, threaded=True, request_handler=Quiet) as server:
        assert server.server_port != 5600
        thread = Thread(target=server.serve_forever)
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


def read_cli(node, base, start="2026-11-16", end="2026-11-16T00:00:07"):
    bin_path = Path(__file__).resolve().parents[1] / "bin/aw-axi.js"
    result = subprocess.run([node, str(bin_path), "foreground", *FLAGS, "--base-url", base,
                             "--start", start, "--end", end], check=False, capture_output=True, text=True, timeout=12)
    assert not result.stderr and "FIXTURE_PRIVATE" not in result.stdout
    return result.returncode, json.loads(result.stdout)


def check(scenario, watcher, node):
    with service(scenario) as (base, received):
        info = local_json(f"{base}/api/0/info")
        # The bundle packaging rewrites the source's info label; it is not an API version.
        assert version("aw-server") == "0.14.0" and info["version"] == "v0.13.2" and info["testing"] is True
        run = subprocess.run([watcher, base, scenario], capture_output=True, check=True, text=True, timeout=20,
                             env={**os.environ, "LOG_LEVEL": "DEBUG"})
        assert not run.stderr
        assert "FIXTURE_PRIVATE" not in run.stdout and "Fixture Editor" not in run.stdout
        print(run.stdout, end="")
        for _, disposition, data in received:
            if disposition == "include":
                assert data == {"screenActivityPolicy": "v1", "screenActivityDisposition": "include",
                                "app": "Fixture Editor", "title": "excluded"}
            else:
                assert set(data) == MARKER

        stored = local_json(f"{base}/api/0/buckets/{BUCKET}/events")
        frames = sorted((offset(event["timestamp"]), event["duration"], event["data"]["screenActivityDisposition"])
                        for event in stored if event["duration"] > 0)
        for event in stored:
            assert "FIXTURE_PRIVATE" not in json.dumps(event)
            if event["data"]["screenActivityDisposition"] != "include":
                assert set(event["data"]) == MARKER

        flag = {"exclude": "exclude", "anonymous": "include-anonymous", "unknown": "unknown"}
        if scenario == "quick":
            assert frames == [(-1, 3, "include"), (2, 0.25, "exclude"), (2.25, 1.75, "include"), (4, 3, "exclude")], frames
            assert [(start, disp) for start, disp, _ in received if start == 2] == [
                (2, "include"), (2, "exclude"), (2, "exclude")]
            assert "retrying" in run.stdout
            prior_exit, prior = read_cli(node, base, "2026-11-15", "2026-11-16")
            assert prior_exit == 0 and prior["totalNs"] == 1_000_000_000
        else:
            assert frames == [(-1, 5, "include"), (4, 3, flag[scenario])], frames
        exit_code, result = read_cli(node, base)
        if scenario == "unknown":
            assert exit_code == 1 and result["code"] == "INVALID_DATA" and result["status"] == "error"
            assert not {"totalNs", "apps", "appBreakdown"} & result.keys()
        elif scenario == "anonymous":
            assert exit_code == 0 and result == {"format": FORMAT, "status": "ok", "totalNs": 7_000_000_000,
                                                  "appBreakdown": "unavailable"}
        else:
            total = 3_750_000_000 if scenario == "quick" else 4_000_000_000
            assert exit_code == 0 and result == {"format": FORMAT, "status": "ok", "totalNs": total,
                "apps": [{"app": "Fixture Editor", "durationNs": total}], "appBreakdown": "available", "hasAppOverlap": False}
        print(json.dumps({"scenario": scenario, "server": "Python /api/0 (in memory)",
                          "infoVersion": info["version"], "stored": frames, "cliExit": exit_code, "cli": result},
                         sort_keys=True))


if __name__ == "__main__":
    watcher, node = map(os.path.abspath, sys.argv[1:3])
    with TemporaryDirectory(prefix="watcher-fixture-", dir=sys.argv[3]) as scratch:
        os.environ.update(HOME=scratch, AW_PROFILE="screen-activity-fixture", AWAXI_REFUSE_5600="1",
                          XDG_DATA_HOME=scratch, XDG_CONFIG_HOME=scratch, XDG_CACHE_HOME=scratch)
        for case in ("exclude", "anonymous", "unknown", "quick"):
            check(case, watcher, node)
