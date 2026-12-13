"""Shared "We save water" supporter counter for www.macdistributors.lk.

Tiny standard-library HTTP service, run in its own container next to the site.
nginx forwards /api/ here, so the page and the counter share one origin.

  GET  /api/save-water            -> {"count": n}
  POST /api/save-water {"add": k} -> {"count": n, "added": k}

Every press counts (as the client asked). Each request adds at most MAX_ADD,
and one visitor IP adds at most LIMIT_PER_MIN per minute, so a script cannot
inflate the number by millions. The total is kept in a small JSON file.
"""
import json
import os
import signal
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DATA = os.environ.get("DATA", "/data/save-water.json")
PORT = int(os.environ.get("PORT", "8080"))
PATH = "/api/save-water"
MAX_ADD = 25
LIMIT_PER_MIN = 600

lock = threading.Lock()
hits = {}
dirty = False


def load():
    try:
        with open(DATA, encoding="utf-8") as f:
            return max(0, int(json.load(f)["count"]))
    except (OSError, ValueError, KeyError, TypeError):
        return 0


count = load()


def save():
    global dirty
    with lock:
        if not dirty:
            return
        value = count
        dirty = False
    os.makedirs(os.path.dirname(DATA) or ".", exist_ok=True)
    tmp = DATA + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump({"count": value, "updated": int(time.time())}, f)
    os.replace(tmp, DATA)


def saver():
    while True:
        time.sleep(2)
        try:
            save()
        except OSError as e:
            print("save failed:", e, file=sys.stderr)


class Handler(BaseHTTPRequestHandler):
    server_version = "counter"
    sys_version = ""

    def log_message(self, *args):
        pass

    def send(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.split("?")[0] != PATH:
            return self.send(404, {"error": "not found"})
        with lock:
            value = count
        self.send(200, {"count": value})

    def do_POST(self):
        global count, dirty
        if self.path.split("?")[0] != PATH:
            return self.send(404, {"error": "not found"})
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        raw = self.rfile.read(min(length, 1024)) if length > 0 else b""
        try:
            add = int(json.loads(raw or b"{}").get("add", 1))
        except (ValueError, AttributeError, TypeError):
            add = 1
        add = max(1, min(MAX_ADD, add))
        ip = (self.headers.get("X-Real-IP") or self.client_address[0]).split(",")[0].strip()
        now = time.time()
        with lock:
            window = hits.get(ip)
            if not window or now - window[0] > 60:
                window = [now, 0]
                hits[ip] = window
            allowed = max(0, min(add, LIMIT_PER_MIN - window[1]))
            window[1] += allowed
            count += allowed
            if allowed:
                dirty = True
            if len(hits) > 5000:
                for key in [k for k, v in hits.items() if now - v[0] > 60]:
                    hits.pop(key, None)
            value = count
        self.send(200, {"count": value, "added": allowed})


def stop(*_):
    save()
    sys.exit(0)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    threading.Thread(target=saver, daemon=True).start()
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    server.daemon_threads = True
    print(f"save-water counter on :{PORT}, count={count}, file={DATA}", flush=True)
    server.serve_forever()
