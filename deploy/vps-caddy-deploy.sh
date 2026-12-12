#!/usr/bin/env bash
# Puts the macdistributors.lk website (the "live" branch of this repo) on a server
# that already runs Caddy, without touching the other sites on that server.
#
#   curl -fsSL https://raw.githubusercontent.com/PyTech95/mac-distributors/main/deploy/vps-caddy-deploy.sh | sudo bash
#
# Safe to run again at any time:
#   - the website files are refreshed (the previous copy is kept as <webroot>.prev)
#   - the Caddy site block is added only once, and only when the domain already
#     points to this server (so Caddy can get the SSL certificate straight away).
#     Pass --force-caddy to add it before the DNS change.
#   - the Caddyfile is backed up first and restored if Caddy rejects the new config.
set -euo pipefail

DOMAIN="macdistributors.lk"
WWW="www.${DOMAIN}"
WEBROOT="/var/www/${DOMAIN}"
REPO="https://github.com/PyTech95/mac-distributors.git"
CADDYFILE="/etc/caddy/Caddyfile"
MARK_BEGIN="# BEGIN ${DOMAIN} (added by vps-caddy-deploy.sh)"
MARK_END="# END ${DOMAIN}"
FORCE_CADDY=0
[ "${1:-}" = "--force-caddy" ] && FORCE_CADDY=1

say() { printf '\n== %s\n' "$*"; }
die() { printf '\n!! %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Run as root (put sudo in front)."

say "Checking the server"
command -v caddy >/dev/null 2>&1 || die "Caddy is not installed as a system program here."
[ -f "$CADDYFILE" ] || die "No $CADDYFILE found. Caddy may run inside Docker on this server; stopping without changes."
systemctl is-active --quiet caddy || die "The caddy service is not running under systemd; stopping without changes."
if ! command -v git >/dev/null 2>&1; then
  apt-get update -qq && apt-get install -y -qq git
fi
caddy version

say "1/3 Website files -> ${WEBROOT}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
git clone --quiet --depth 1 --branch live "$REPO" "$TMP/site"
rm -rf "$TMP/site/.git"
[ -f "$TMP/site/index.html" ] || die "The download has no index.html; nothing was changed."
chmod -R a+rX "$TMP/site"
mkdir -p /var/www
rm -rf "${WEBROOT}.new"
mv "$TMP/site" "${WEBROOT}.new"
if [ -d "$WEBROOT" ]; then
  rm -rf "${WEBROOT}.prev"
  mv "$WEBROOT" "${WEBROOT}.prev"
fi
mv "${WEBROOT}.new" "$WEBROOT"
echo "Files in place: $(find "$WEBROOT" -type f | wc -l) files, $(find "$WEBROOT" -name index.html | wc -l) pages"

say "2/3 Caddy site block"
if grep -qF "$MARK_BEGIN" "$CADDYFILE"; then
  echo "Already in the Caddyfile; left as it is. The new files are live for it now."
  ADD_BLOCK=0
elif grep -qE "(^|[[:space:],])(www\.)?${DOMAIN//./\\.}([[:space:],{:]|$)" "$CADDYFILE"; then
  die "The Caddyfile already mentions ${DOMAIN} in a block this script did not add. Files are updated; please merge by hand."
else
  SERVER_IPS=" $(hostname -I 2>/dev/null || true) $(curl -fsS -4 --max-time 5 https://api.ipify.org 2>/dev/null || true) "
  RESOLVED="$( (getent ahostsv4 "$DOMAIN" 2>/dev/null || true) | awk 'NR==1{print $1}')"
  echo "This server: ${SERVER_IPS}"
  echo "${DOMAIN} points to: ${RESOLVED:-nothing}"
  if [ -n "$RESOLVED" ] && [[ "$SERVER_IPS" == *" $RESOLVED "* ]]; then
    ADD_BLOCK=1
  elif [ "$FORCE_CADDY" -eq 1 ]; then
    echo "Domain does not point here yet, adding the block anyway (--force-caddy)."
    ADD_BLOCK=1
  else
    ADD_BLOCK=0
    echo "The domain does not point to this server yet, so the Caddy block was NOT added."
    echo "After the DNS change, run this same command again to switch the site on."
  fi
fi

if [ "$ADD_BLOCK" -eq 1 ]; then
  BACKUP="${CADDYFILE}.bak-$(date +%Y%m%d-%H%M%S)"
  cp -a "$CADDYFILE" "$BACKUP"
  cat >> "$CADDYFILE" <<EOF

${MARK_BEGIN}
${WWW} {
	root * ${WEBROOT}
	encode zstd gzip
	@assets path /assets/*
	header @assets Cache-Control "public, max-age=2592000"
	header X-Content-Type-Options nosniff
	file_server
	handle_errors {
		@notfound expression {err.status_code} == 404
		handle @notfound {
			root * ${WEBROOT}
			rewrite * /404.html
			file_server
		}
	}
}

${DOMAIN} {
	redir https://${WWW}{uri} permanent
}
${MARK_END}
EOF
  if (cd /etc/caddy && caddy validate --config "$CADDYFILE" --adapter caddyfile >/tmp/caddy-validate.log 2>&1); then
    systemctl reload caddy
    echo "Caddy reloaded with the new site. Backup of the old Caddyfile: $BACKUP"
  else
    cp -a "$BACKUP" "$CADDYFILE"
    cat /tmp/caddy-validate.log
    die "Caddy rejected the new block, so the old Caddyfile was put back. Other sites are untouched."
  fi
fi

say "3/3 Check"
if [ "$ADD_BLOCK" -eq 1 ] || grep -qF "$MARK_BEGIN" "$CADDYFILE"; then
  sleep 3
  for path in / /water-taps-kandy/ /sitemap.xml /robots.txt /no-such-page/; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 --resolve "${WWW}:443:127.0.0.1" "https://${WWW}${path}" 2>/dev/null || true)"
    echo "  https://${WWW}${path} -> ${code}"
  done
  echo "(000 right after the DNS change just means the SSL certificate is still being issued; check again in a minute.)"
else
  echo "  Skipped: the site is switched on after the DNS change."
fi
echo
echo "Done."
