#!/usr/bin/env bash
# Demo-VPS deploy, triggered by .github/workflows/deploy-demo.yml.
#
# This file is the reference copy. On the VPS it is installed root-owned as
# /usr/local/sbin/thorotest-demo-deploy and is NOT executed from the checkout,
# so a pushed tag cannot change what runs with root privileges.
#
# One-time VPS setup (as root):
#   install -m 755 scripts/deploy-demo.sh /usr/local/sbin/thorotest-demo-deploy
#   useradd --system --create-home --shell /bin/sh thorodeploy   # no password
#   echo 'thorodeploy ALL=(root) NOPASSWD: /usr/local/sbin/thorotest-demo-deploy *' \
#     > /etc/sudoers.d/thorotest-demo-deploy && chmod 440 /etc/sudoers.d/thorotest-demo-deploy
#   # ~thorodeploy/.ssh/authorized_keys — the key may only trigger a deploy:
#   restrict,command="sudo -n /usr/local/sbin/thorotest-demo-deploy \"$SSH_ORIGINAL_COMMAND\"" ssh-ed25519 AAAA… github-actions
#
# The SSH command line is the ref to deploy: a release tag (vX.Y.Z) or `main`.
# Code is fetched and built as the app user; the database is dumped before the
# schema bootstrap. Output reaches public CI logs, so application logs are not
# echoed — inspect `journalctl -u thorotest-demo` on the VPS instead.
set -euo pipefail

REF="${1:-}"
[[ "$REF" =~ ^(v[0-9]+\.[0-9]+\.[0-9]+|main)$ ]] || { echo "[deploy] refusing ref: '$REF'" >&2; exit 2; }

APP_DIR="${APP_DIR:-/var/www/thorotest-demo}"
APP_USER="${APP_USER:-www-data}"
SERVICE="${SERVICE:-thorotest-demo}"
REPO_URL="${REPO_URL:-https://github.com/ecamuto/thorotest.git}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/thorotest-demo}"
CACHE_DIR="${CACHE_DIR:-/var/cache/thorotest-demo}"
HEALTH_URL="${HEALTH_URL:-http://127.0.0.1:8001/health}"

exec 9>/run/lock/thorotest-demo-deploy.lock
flock -n 9 || { echo "[deploy] another deploy is running" >&2; exit 3; }

install -d -m 700 "$BACKUP_DIR"
install -d -m 755 -o "$APP_USER" -g "$APP_USER" "$CACHE_DIR"
as_app() {
  runuser -u "$APP_USER" -- env HOME="$CACHE_DIR" npm_config_cache="$CACHE_DIR/npm" \
    PIP_CACHE_DIR="$CACHE_DIR/pip" "$@"
}
cd "$APP_DIR"
from="$(as_app git describe --tags --always)"
echo "[deploy] $from -> $REF"

echo "[deploy] db backup..."
cnf="$(mktemp)"
trap 'rm -f "$cnf"' EXIT
db="$(python3 - "$APP_DIR/.env" "$cnf" <<'PY'
import re, sys, urllib.parse
url = next(l.split("=", 1)[1].strip().strip("\"'") for l in open(sys.argv[1]) if l.startswith("DATABASE_URL="))
m = re.match(r"mysql(?:\+\w+)?://([^:@/]+):([^@]*)@([^:/]+)(?::(\d+))?/([\w-]+)", url)
if not m:
    sys.exit("DATABASE_URL is not a MySQL URL")
with open(sys.argv[2], "w") as f:
    f.write(f"[client]\nuser={urllib.parse.unquote(m[1])}\npassword={urllib.parse.unquote(m[2])}\n"
            f"host={m[3]}\nport={m[4] or 3306}\n")
print(m[5])
PY
)"
dump="$BACKUP_DIR/$db-$from-$(date +%Y%m%d-%H%M%S).sql.gz"
mysqldump --defaults-extra-file="$cnf" --single-transaction --no-tablespaces "$db" | gzip > "$dump"
chmod 600 "$dump"
ls -t "$BACKUP_DIR"/*.sql.gz | tail -n +6 | xargs -r rm --

echo "[deploy] checkout..."
as_app git fetch --quiet --force --tags "$REPO_URL" "+refs/heads/main:refs/remotes/origin/main"
target="refs/tags/$REF"
[ "$REF" = main ] && target="refs/remotes/origin/main"
as_app git -c advice.detachedHead=false checkout --quiet --force --detach "$target"

echo "[deploy] python deps..."
as_app ./venv/bin/pip install -q --disable-pip-version-check -r requirements.txt

echo "[deploy] frontend build..."
as_app npm ci --no-audit --no-fund --silent
as_app npm run build --silent >/dev/null 2>&1 || { echo "[deploy] frontend build failed" >&2; exit 1; }

echo "[deploy] schema bootstrap..."
as_app ./venv/bin/python -m backend.bootstrap >/dev/null 2>&1 || {
  echo "[deploy] bootstrap failed (db backup: $dump); service left running the previous code" >&2
  exit 1
}

echo "[deploy] restart..."
systemctl restart "$SERVICE"
for _ in $(seq 1 30); do
  curl -sf --max-time 5 "$HEALTH_URL" >/dev/null && {
    echo "[deploy] OK — now at $(as_app git describe --tags --always)"
    exit 0
  }
  sleep 2
done
echo "[deploy] health check failed after restart (db backup: $dump); see journalctl -u $SERVICE" >&2
exit 1
