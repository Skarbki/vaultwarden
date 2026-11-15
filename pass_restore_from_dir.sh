#!/bin/bash
# Runs ON the QNAP. Throw-away Vaultwarden restored from a data/ directory supplied by hand (e.g. decrypted off-site backup).
#   pass_restore_from_dir.sh start <dir-with-data>   new volume <- <dir>/data, container with own MAC, HTTPS (self-signed), no SMTP
#   pass_restore_from_dir.sh stop                    remove container, volume, certs (the supplied dir is removed too)
set -uo pipefail
export PATH=/share/CACHEDEV2_DATA/.qpkg/container-station/bin:$PATH
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$SCRIPT_DIR/pass_web.conf"
export DOCKER_CONFIG=${DOCKER_CONFIG:-$PW_ROOT_DIR/.docker}
C=pass_restore_file; V=pw_restore_file_vol; D=$PW_ROOT_DIR/_restore_file_demo
MAC=${PW_DEMO_MAC:-02:42:9f:fb:de:f2}
IMG=$(grep -m1 "image: $PW_IMAGE:" "$PW_ROOT_DIR/pass_web/docker-compose.yml" | sed 's/.*image: //' | tr -d ' \r')
SRC=${2:-}

stop() { docker rm -f $C >/dev/null 2>&1; docker volume rm $V >/dev/null 2>&1; rm -rf "$D"; [ -n "$SRC" ] && rm -rf "$SRC"; }
[ "${1:-}" = "stop" ] && { stop; echo "REMOVED"; exit 0; }
[ -f "$SRC/data/db.sqlite3" ] && [ -f "$SRC/data/rsa_key.pem" ] || { echo "missing $SRC/data/db.sqlite3 or rsa_key.pem"; exit 1; }

SRC_KEEP=$SRC; SRC=""; stop; SRC=$SRC_KEEP
mkdir -p "$D/ssl"; umask 077
docker volume create $V >/dev/null
docker run --rm -v $V:/data -v "$SRC/data":/in:ro "$PW_HELPER_IMAGE" sh -c 'cp -a /in/. /data/ && ls /data | tr "\n" " "'; echo
echo "integrity_check of the restored copy: $(docker run --rm -v $V:/d "$PW_HELPER_IMAGE" sqlite3 /d/db.sqlite3 'pragma integrity_check' 2>&1 | head -1)"
# settings from production env WITHOUT SMTP (the demo must never send mail)
grep -vE '^(SMTP_|DOMAIN=)' "$PW_ROOT_DIR/pass_web/pass_web.env" > "$D/demo.env"
openssl req -x509 -nodes -newkey rsa:2048 -days 3 -subj "/CN=vaultwarden-restore-demo" -keyout "$D/ssl/key.pem" -out "$D/ssl/cert.pem" 2>/dev/null
chmod 644 "$D/ssl/"*.pem
run() { docker rm -f $C >/dev/null 2>&1
  docker run -d --name $C --network "$PW_NETWORK" --mac-address $MAC --env-file "$D/demo.env" -e DOMAIN="$1" \
    -e ROCKET_PORT=443 -e ROCKET_TLS='{certs="/ssl/cert.pem",key="/ssl/key.pem"}' -v $V:/data -v "$D/ssl":/ssl:ro "$IMG" >/dev/null; }
run https://localhost
IP=""; for i in $(seq 1 30); do sleep 4; IP=$(docker inspect $C --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}'); [ -n "$IP" ] && break; done
echo "IP=$IP"
[ -n "$IP" ] && run "https://$IP"
H=""; for i in $(seq 1 30); do sleep 4; H=$(docker inspect $C --format '{{.State.Health.Status}}' 2>/dev/null); [ "$H" = healthy ] && break; done
echo "health=$H image=$IMG mac=$(docker inspect $C --format '{{range .NetworkSettings.Networks}}{{.MacAddress}}{{end}}')"
echo "version=$(curl -sk -m 10 https://$IP/api/version 2>/dev/null)"
echo "counts=$(docker run --rm -v $V:/d "$PW_HELPER_IMAGE" sh -c 'echo $(sqlite3 /d/db.sqlite3 "select count(*) from users")/$(sqlite3 /d/db.sqlite3 "select count(*) from ciphers")/$(sqlite3 /d/db.sqlite3 "select count(*) from organizations")')"
echo "DEMO_URL=https://$IP"
