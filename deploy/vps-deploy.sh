#!/usr/bin/env bash
# Puts www.macdistributors.lk on the PyTech VPS (Docker + shared "edge" Caddy proxy),
# the same way the other sites there are run: a small nginx container on the
# "edge" network, and a site block in the edge Caddyfile. Other sites are untouched.
#
#   curl -fsSL https://raw.githubusercontent.com/PyTech95/mac-distributors/main/deploy/vps-deploy.sh | bash
#
# Safe to run again: it refreshes the website files and adds the Caddy block only once.
set -euo pipefail

DOMAIN="macdistributors.lk"
WWW="www.${DOMAIN}"
SERVER_IP="189.31.46.245"
APP_DIR="/docker/macdistributors"
REPO="https://github.com/PyTech95/mac-distributors.git"
EDGE_CADDYFILE="/docker/farmerfoods/deploy/edge/Caddyfile"
EDGE="edge-caddy-1"
SITE="macdistributors-site"
COUNTER="macdistributors-counter"
MARK_BEGIN="# BEGIN ${DOMAIN} (added by mac-distributors/deploy/vps-deploy.sh)"
MARK_END="# END ${DOMAIN}"

say() { printf '\n== %s\n' "$*"; }
die() { printf '\n!! %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Run as root."
say "Checking the server"
docker network inspect edge >/dev/null 2>&1 || die "Docker network 'edge' not found; stopping without changes."
[ "$(docker inspect -f '{{.State.Running}}' "$EDGE" 2>/dev/null)" = "true" ] || die "$EDGE is not running; stopping without changes."
[ -f "$EDGE_CADDYFILE" ] || die "$EDGE_CADDYFILE not found; stopping without changes."
command -v git >/dev/null 2>&1 || { apt-get update -qq && apt-get install -y -qq git; }
echo "ok: docker, edge network, $EDGE, Caddyfile"

say "1/4 Website files -> ${APP_DIR}/site"
mkdir -p "$APP_DIR"
if [ -d "$APP_DIR/site/.git" ]; then
  git -C "$APP_DIR/site" fetch --quiet --depth 1 origin live
  git -C "$APP_DIR/site" reset --quiet --hard FETCH_HEAD
else
  rm -rf "$APP_DIR/site.new"
  git clone --quiet --depth 1 --branch live "$REPO" "$APP_DIR/site.new"
  [ -f "$APP_DIR/site.new/index.html" ] || die "Download has no index.html; nothing changed."
  rm -rf "$APP_DIR/site"
  mv "$APP_DIR/site.new" "$APP_DIR/site"
fi
chmod -R a+rX "$APP_DIR/site"
echo "$(find "$APP_DIR/site" -path '*/.git' -prune -o -type f -print | wc -l) files, $(find "$APP_DIR/site" -name index.html | wc -l) pages"

say "2/4 nginx container ($SITE) and the We save water counter ($COUNTER)"
mkdir -p "$APP_DIR/counter" "$APP_DIR/data"
cat > "$APP_DIR/counter/counter.py" <<'PYEOF'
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
PYEOF
[ -f "$APP_DIR/nginx.conf" ] && cp -a "$APP_DIR/nginx.conf" "$APP_DIR/nginx.conf.bak"
# Written in place (same file), because the container mounts this single file.
cat > "$APP_DIR/nginx.conf" <<'EOF'
server {
    listen 80;
    server_name _;
    root /usr/share/nginx/html;
    index index.html;
    absolute_redirect off;
    server_tokens off;

    location ~ /\. { return 404; }
    # Pages are re-checked on every visit, so updates show at once (304 when unchanged).
    location / { try_files $uri $uri/ =404; add_header Cache-Control "no-cache"; }
    location /assets/ {
        expires 30d;
        add_header Cache-Control "public";
        try_files $uri =404;
    }
    # "We save water" supporter counter (separate small container).
    location /api/ {
        resolver 127.0.0.11 valid=30s ipv6=off;
        set $counter http://macdistributors-counter:8080;
        proxy_pass $counter;
        proxy_http_version 1.1;
        proxy_set_header X-Real-IP $http_x_forwarded_for;
        proxy_connect_timeout 3s;
        proxy_read_timeout 10s;
        client_max_body_size 4k;
        proxy_hide_header Cache-Control;
        add_header Cache-Control "no-store" always;
    }
    error_page 404 /404.html;
}
EOF
cat > "$APP_DIR/docker-compose.yml" <<EOF
# www.${DOMAIN} - static site behind the shared edge Caddy proxy.
# Update the site:  bash -c "\$(curl -fsSL https://raw.githubusercontent.com/PyTech95/mac-distributors/main/deploy/vps-deploy.sh)"
name: macdistributors
services:
  site:
    image: nginx:alpine
    container_name: ${SITE}
    restart: unless-stopped
    volumes:
      - ./site:/usr/share/nginx/html:ro
      - ./nginx.conf:/etc/nginx/conf.d/default.conf:ro
    networks: [edge]
  counter:
    image: python:3.13-alpine
    container_name: ${COUNTER}
    restart: unless-stopped
    command: ["python", "-u", "/app/counter.py"]
    environment:
      - DATA=/data/save-water.json
    volumes:
      - ./counter:/app:ro
      - ./data:/data
    networks: [edge]
networks:
  edge:
    external: true
    name: edge
EOF
docker compose -f "$APP_DIR/docker-compose.yml" up -d --quiet-pull
docker restart "$COUNTER" >/dev/null
sleep 2
if docker exec "$SITE" nginx -t >/tmp/macdist-nginx.log 2>&1; then
  docker exec "$SITE" nginx -s reload >/dev/null 2>&1 || true
else
  tail -3 /tmp/macdist-nginx.log
  if [ -f "$APP_DIR/nginx.conf.bak" ]; then cat "$APP_DIR/nginx.conf.bak" > "$APP_DIR/nginx.conf"; docker exec "$SITE" nginx -s reload >/dev/null 2>&1 || true; fi
  die "nginx rejected the new config, so the previous one was put back. The site keeps running."
fi
for p in / /water-taps-kandy/ /water-taps-kandy /sitemap.xml /no-such-page/ /api/save-water; do
  line="$(docker exec "$EDGE" wget -S -q -O /dev/null "http://${SITE}${p}" 2>&1 | grep -m1 'HTTP/' || true)"
  echo "  ${p} -> ${line:-HTTP 404 (or no answer)}"
done

say "3/4 Edge Caddy site block"
if grep -qF "$MARK_BEGIN" "$EDGE_CADDYFILE"; then
  echo "Already in the Caddyfile; nothing to add."
elif grep -qE "(^|[[:space:],])(www\.)?${DOMAIN//./\\.}([[:space:],{:]|$)" "$EDGE_CADDYFILE"; then
  die "The Caddyfile already mentions ${DOMAIN} in a block this script did not add. Please merge by hand."
else
  BACKUP="${EDGE_CADDYFILE}.bak-$(date +%Y%m%d-%H%M%S)"
  cp -a "$EDGE_CADDYFILE" "$BACKUP"
  # Append in place (same file), because the container mounts this single file.
  cat >> "$EDGE_CADDYFILE" <<EOF

${MARK_BEGIN}
${WWW} {
    encode zstd gzip
    reverse_proxy ${SITE}:80
}
${DOMAIN} {
    redir https://${WWW}{uri} permanent
}
${MARK_END}
EOF
  if docker exec "$EDGE" caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/tmp/macdist-validate.log 2>&1; then
    docker exec "$EDGE" caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile
    echo "Caddy reloaded (no restart, other sites kept running). Backup: $BACKUP"
  else
    cat "$BACKUP" > "$EDGE_CADDYFILE"
    tail -5 /tmp/macdist-validate.log
    die "Caddy rejected the block, so the old Caddyfile was put back. Other sites are untouched."
  fi
fi

say "4/4 SSL as soon as the domain points here"
cat > "$APP_DIR/ssl-watch.sh" <<EOF
#!/bin/sh
# Temporary helper (ends by itself). Waits until ${DOMAIN} and ${WWW} point to ${SERVER_IP}
# in public DNS, then makes Caddy fetch the SSL certificates straight away instead of
# waiting for its next scheduled retry. Log: ${APP_DIR}/ssl-watch.log
log() { echo "\$(date '+%F %T') \$*"; }
points() {
  for u in "https://cloudflare-dns.com/dns-query?name=\$1&type=A" "https://dns.google/resolve?name=\$1&type=A"; do
    curl -fsS --max-time 10 -H 'accept: application/dns-json' "\$u" 2>/dev/null | grep -q '"${SERVER_IP}"' && return 0
  done
  return 1
}
https_ok() { [ "\$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 --resolve ${WWW}:443:127.0.0.1 https://${WWW}/)" = "200" ]; }
reload() { docker exec ${EDGE} caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile --force >/dev/null 2>&1 && log "Caddy reloaded to retry SSL"; }
log "watching DNS for ${DOMAIN}"
end=\$(( \$(date +%s) + 14*24*3600 ))
while [ \$(date +%s) -lt \$end ]; do
  if points ${DOMAIN} && points ${WWW}; then
    log "DNS now points here"
    n=0
    while [ \$n -lt 288 ]; do
      if https_ok; then log "https://${WWW}/ is live with SSL. Done."; exit 0; fi
      [ \$((n % 6)) -eq 0 ] && reload
      n=\$((n+1)); sleep 300
    done
    log "SSL still not working after 24h; check 'docker logs ${EDGE}'"; exit 1
  fi
  sleep 120
done
log "gave up after 14 days without the DNS change"
EOF
chmod +x "$APP_DIR/ssl-watch.sh"
pkill -f "$APP_DIR/ssl-watch.sh" 2>/dev/null || true
setsid nohup sh "$APP_DIR/ssl-watch.sh" >> "$APP_DIR/ssl-watch.log" 2>&1 < /dev/null &
sleep 1
pgrep -f "$APP_DIR/ssl-watch.sh" >/dev/null && echo "SSL watcher running (log: $APP_DIR/ssl-watch.log)"

say "Check through the proxy (before the DNS change this shows a redirect to https, which is expected)"
echo "  http://${WWW}/ -> $(curl -s -o /dev/null -w '%{http_code}' -H "Host: ${WWW}" http://127.0.0.1/)"
echo "  http://${DOMAIN}/ -> $(curl -s -o /dev/null -w '%{http_code}' -H "Host: ${DOMAIN}" http://127.0.0.1/)"
echo
echo "Done. The site goes live as soon as the domain's DNS points to ${SERVER_IP}."
