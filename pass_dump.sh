#!/bin/bash
# Runs ON the QNAP. Creates ONE consistent, UNENCRYPTED export of Vaultwarden for off-site backup:
#   $PW_ROOT_DIR/_vw_export.tar  (mode 600) - the caller streams it away, encrypts it and calls this script again with "clean".
# Production is only read (data volume mounted read-only). Secrets are never printed.
#   pass_dump.sh          create the export, print manifest lines, last line: DUMP=OK|FAILED
#   pass_dump.sh clean    remove the export
set -uo pipefail
export PATH=/share/CACHEDEV2_DATA/.qpkg/container-station/bin:$PATH
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "${PW_CONF:-$SCRIPT_DIR/pass_web.conf}" || { echo "DUMP=FAILED cannot read pass_web.conf"; exit 1; }
export DOCKER_CONFIG=${DOCKER_CONFIG:-$PW_ROOT_DIR/.docker}

STAGE=$PW_ROOT_DIR/_vw_export
TAR=$PW_ROOT_DIR/_vw_export.tar
APP_DIR=${PW_COMPOSE_DIR:-$PW_ROOT_DIR/pass_web}

if [ "${1:-}" = "clean" ]; then rm -rf "$STAGE" "$TAR"; echo "CLEANED"; exit 0; fi

fail() { echo "DUMP=FAILED $*"; rm -rf "$STAGE" "$TAR"; exit 1; }
umask 077
rm -rf "$STAGE" "$TAR"; mkdir -p "$STAGE/data" "$STAGE/config" || fail "cannot create staging dir"

# 1) data volume (read-only): online SQLite backup + keys + attachments + sends + config.json if present
docker run --rm -e U="$(id -u)" -e G="$(id -g)" -v "$PW_VOLUME":/data:ro -v "$STAGE/data":/out "$PW_HELPER_IMAGE" sh -c '
  sqlite3 /data/db.sqlite3 ".backup /out/db.sqlite3" || exit 1
  [ -f /data/rsa_key.pem ] && cp -p /data/rsa_key.pem /out/
  for d in attachments sends; do [ -d /data/$d ] && cp -a /data/$d /out/; done
  [ -f /data/config.json ] && cp -p /data/config.json /out/
  chown -R "$U:$G" /out' || fail "data export failed"

# 2) verify the copy (not the live file)
ic=$(docker run --rm -v "$STAGE/data":/d "$PW_HELPER_IMAGE" sqlite3 /d/db.sqlite3 'pragma integrity_check' 2>/dev/null)
[ "$ic" = "ok" ] || fail "integrity_check on the copy: $ic"
counts=$(docker run --rm -v "$STAGE/data":/d "$PW_HELPER_IMAGE" sh -c 'echo $(sqlite3 /d/db.sqlite3 "select count(*) from users")/$(sqlite3 /d/db.sqlite3 "select count(*) from ciphers")/$(sqlite3 /d/db.sqlite3 "select count(*) from organizations")')
[ -f "$STAGE/data/rsa_key.pem" ] || fail "rsa_key.pem missing"

# 3) configuration (compose + conf + env with the SMTP password; the tar is encrypted before it leaves this host's control)
cp -p "$APP_DIR/docker-compose.yml" "$STAGE/config/" || fail "compose missing"
cp -p "$SCRIPT_DIR/pass_web.conf" "$STAGE/config/"
cp -p "$APP_DIR/pass_web.env" "$STAGE/config/" || fail "pass_web.env missing"
ver=$(docker exec "$PW_CONTAINER" sh -c 'curl -s http://127.0.0.1:80/api/version' 2>/dev/null | tr -d '"')
{ echo "created_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"; echo "vaultwarden_version=$ver"; echo "users_ciphers_orgs=$counts"; echo "sqlite_integrity=$ic"; } > "$STAGE/MANIFEST.txt"

tar -C "$STAGE" -cf "$TAR" . || fail "tar failed"
chmod 600 "$TAR"; rm -rf "$STAGE"
cat "$TAR" > /dev/null || fail "tar unreadable"
echo "MANIFEST: version=$ver counts=$counts integrity=$ic size_bytes=$(wc -c < "$TAR")"
echo "DUMP=OK"
