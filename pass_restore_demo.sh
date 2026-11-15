#!/bin/bash
# Runs ON the QNAP. Throw-away Vaultwarden built from a FRESH EXPORT (same file set as the off-site backup) so the restore can be tried by hand.
#   pass_restore_demo.sh start   export -> new volume -> container with own MAC, HTTPS (self-signed), SMTP disabled; prints IP
#   pass_restore_demo.sh stop    remove container, volume, certs, export
set -uo pipefail
export PATH=/share/CACHEDEV2_DATA/.qpkg/container-station/bin:$PATH
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$SCRIPT_DIR/pass_web.conf"
export DOCKER_CONFIG=${DOCKER_CONFIG:-$PW_ROOT_DIR/.docker}
C=pass_restore_demo; V=pw_restore_demo_vol; D=$PW_ROOT_DIR/_restore_demo
MAC=${PW_DEMO_MAC:-02:42:9f:fb:de:f1}
IMG=$(grep -m1 "image: $PW_IMAGE:" "$PW_ROOT_DIR/pass_web/docker-compose.yml" | sed 's/.*image: //' | tr -d ' \r')

stop() { docker rm -f $C >/dev/null 2>&1; docker volume rm $V >/dev/null 2>&1; rm -rf "$D"; bash "$SCRIPT_DIR/pass_dump.sh" clean >/dev/null 2>&1; }
[ "${1:-}" = "stop" ] && { stop; echo "REMOVED"; exit 0; }

stop; mkdir -p "$D/ssl" "$D/x"; umask 077
bash "$SCRIPT_DIR/pass_dump.sh" | tail -2 || exit 1
tar -C "$D/x" -xf "$PW_ROOT_DIR/_vw_export.tar" || exit 1
bash "$SCRIPT_DIR/pass_dump.sh" clean >/dev/null
docker volume create $V >/dev/null
# restore step exactly as in the README: data/ -> data volume
docker run --rm -v $V:/data -v "$D/x/data":/in:ro "$PW_HELPER_IMAGE" sh -c 'cp -a /in/. /data/ && ls /data | tr "\n" " "'; echo
# env: production settings WITHOUT SMTP (the demo must never send mail) and with its own address
grep -vE '^(SMTP_|DOMAIN=)' "$D/x/config/pass_web.env" > "$D/demo.env"
openssl req -x509 -nodes -newkey rsa:2048 -days 3 -subj "/CN=vaultwarden-restore-demo" -keyout "$D/ssl/key.pem" -out "$D/ssl/cert.pem" 2>/dev/null
chmod 644 "$D/ssl/"*.pem
run() { docker rm -f $C >/dev/null 2>&1
  docker run -d --name $C --network "$PW_NETWORK" --mac-address $MAC --env-file "$D/demo.env" -e DOMAIN="$1" \
    -e ROCKET_PORT=443 -e ROCKET_TLS='{certs="/ssl/cert.pem",key="/ssl/key.pem"}' -v $V:/data -v "$D/ssl":/ssl:ro "$IMG" >/dev/null; }
run https://localhost
for i in $(seq 1 30); do sleep 4; IP=$(docker inspect $C --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}'); [ -n "$IP" ] && break; done
echo "IP=$IP"
if [ -n "$IP" ]; then run "https://$IP"; fi
for i in $(seq 1 30); do sleep 4; H=$(docker inspect $C --format '{{.State.Health.Status}}' 2>/dev/null); [ "$H" = healthy ] && break; done
echo "health=$H image=$IMG mac=$(docker inspect $C --format '{{range .NetworkSettings.Networks}}{{.MacAddress}}{{end}}')"
echo "version=$(curl -sk -m 10 https://$IP/api/version 2>/dev/null)"
echo "counts=$(docker run --rm -v $V:/d "$PW_HELPER_IMAGE" sh -c 'echo $(sqlite3 /d/db.sqlite3 "select count(*) from users")/$(sqlite3 /d/db.sqlite3 "select count(*) from ciphers")/$(sqlite3 /d/db.sqlite3 "select count(*) from organizations")')"
echo "DEMO_URL=https://$IP"
