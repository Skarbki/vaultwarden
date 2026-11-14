#!/bin/bash
# Throw-away test of pass_update.sh on a COPY of production data (container pass_web_test, volume pw_test_vol, other MAC).
# Production is only read. Environment-specific values come from pass_web.conf; the test overrides only what must differ.
set -u
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$SCRIPT_DIR/pass_web.conf"                        # production values (we read them BEFORE overriding)
export PATH=/share/CACHEDEV2_DATA/.qpkg/container-station/bin:$PATH DOCKER_CONFIG=${DOCKER_CONFIG:-$PW_ROOT_DIR/.docker}
PROD_VOLUME=$PW_VOLUME; PROD_CONTAINER=$PW_CONTAINER; PROD_COMPOSE=$PW_ROOT_DIR/pass_web/docker-compose.yml
T=$PW_ROOT_DIR/_pw_test; B=$PW_ROOT_DIR/_pw_test_backups; F=$PW_ROOT_DIR/_pw_test_flag
TEST_MAC=${PW_TEST_MAC:-02:42:9f:fb:de:f0}; OLD=${PW_TEST_OLD_VERSION:-1.37.2}; NEW=${PW_TEST_NEW_VERSION:-1.37.5}
export PW_CONTAINER=pass_web_test PW_VOLUME=pw_test_vol PW_PROJECT=pass_web_test PW_COMPOSE_DIR=$T PW_MAC=$TEST_MAC PW_SKIP_PUBLIC=1 PW_BACKUP_DIR=$B PW_FLAG=$F
H=$PW_HELPER_IMAGE
counts() { docker run --rm -v "$1":/d "$H" sh -c 'echo $(sqlite3 /d/db.sqlite3 "select count(*) from users")/$(sqlite3 /d/db.sqlite3 "select count(*) from ciphers")/$(sqlite3 /d/db.sqlite3 "select count(*) from organizations")'; }
cleanup() { docker compose -p pass_web_test -f $T/docker-compose.yml down >/dev/null 2>&1; docker rm -f pass_web_test >/dev/null 2>&1; docker volume rm pw_test_vol >/dev/null 2>&1; rm -rf $T $B $F; }
up() { docker compose -p pass_web_test -f $T/docker-compose.yml up -d 2>&1 | tail -1; sleep 45; docker inspect pass_web_test --format 'health={{.State.Health.Status}} mac={{range .NetworkSettings.Networks}}{{.MacAddress}}{{end}}'; docker exec pass_web_test sh -c 'curl -s http://127.0.0.1:80/api/version'; echo; }

cleanup; mkdir -p $T $B
echo "### 0. copy production data into the test volume (production read-only)"
docker volume create pw_test_vol >/dev/null
SRC=$(counts "$PROD_VOLUME:ro" 2>/dev/null || counts "$PROD_VOLUME"); echo "production counts users/ciphers/orgs: $SRC"
docker run --rm -v "$PROD_VOLUME":/data:ro -v pw_test_vol:/out "$H" sh -c 'sqlite3 /data/db.sqlite3 ".backup /out/db.sqlite3" && cp -p /data/rsa_key.pem /out/ && cp -a /data/attachments /data/sends /out/ && echo copy ok'
cp "$SCRIPT_DIR/docker-compose.yml" $T/docker-compose.yml; cp "$(dirname "$PROD_COMPOSE")/pass_web.env" $T/pass_web.env; chmod 600 $T/pass_web.env
sed -i "s#\(image: $PW_IMAGE:\).*#\1$OLD#" $T/docker-compose.yml
docker image inspect "$PW_IMAGE:$OLD" >/dev/null 2>&1 || docker pull "$PW_IMAGE:$OLD" >/dev/null 2>&1 || docker tag "$PW_IMAGE:pass-prev" "$PW_IMAGE:$OLD"
docker compose -p pass_web_test -f $T/docker-compose.yml config | grep -E "container_name|mac_address|image:|name: pw_test_vol|name: qnet"
echo "### 1. test container on the OLD image ($OLD)"; up
echo "### 2. UPDATE to $NEW -> expect RESULT=UPDATED and compose pinned to $NEW"
bash $SCRIPT_DIR/pass_update.sh vaultwarden $NEW 2>&1 | grep -vE "health try" | cut -c1-200 | tail -n 8
grep "image:" $T/docker-compose.yml; echo "counts: $(counts pw_test_vol) (production: $SRC)"
echo "### 3. second run -> expect UP_TO_DATE"; bash $SCRIPT_DIR/pass_update.sh vaultwarden $NEW 2>&1 | grep -E "RESULT" | cut -c1-200
echo "### 4. ROLLBACK: back to $OLD, then update to $NEW with a bad env value + sabotage"
docker compose -p pass_web_test -f $T/docker-compose.yml down >/dev/null 2>&1; sed -i "s#\(image: $PW_IMAGE:\).*#\1$OLD#" $T/docker-compose.yml; up
echo "LOGIN_RATELIMIT_MAX_BURST=70000" >> $T/pass_web.env
HEALTH_RETRIES=6 PW_TEST_SABOTAGE=1 bash $SCRIPT_DIR/pass_update.sh vaultwarden $NEW 2>&1 | grep -vE "health try" | cut -c1-200 | tail -n 6
grep "image:" $T/docker-compose.yml; echo "counts after rollback: $(counts pw_test_vol) (production: $SRC)"
docker exec pass_web_test sh -c 'curl -s http://127.0.0.1:80/api/version'; echo
echo "### production untouched:"; docker ps --format '{{.Names}} | {{.Image}} | {{.Status}}' | grep -E "^$PROD_CONTAINER "; grep "image:" "$PROD_COMPOSE"
cleanup; echo "CLEANED (volumes left: $(docker volume ls -q | grep -c pw_test_vol))"
