#!/bin/bash
# Vaultwarden (pass_web) update - runs ON the QNAP as user hermes.
#   pass_update.sh vaultwarden [VERSION]  pull vaultwarden/server:VERSION (default: latest), pin it in compose, replace container, verify, roll back on failure
#   pass_update.sh --adopt                one-off: only recreate the container from the compose file (same image), verify
# Environment overrides for TESTING on a throw-away copy (never used in production):
#   PW_CONF (alternative conf file), PW_CONTAINER, PW_VOLUME, PW_MAC, PW_PROJECT, PW_COMPOSE_DIR, PW_PUBLIC_URL, PW_SKIP_PUBLIC=1, PW_BACKUP_DIR, PW_FLAG
# Defaults (your values) are in pass_web.conf - change them THERE, not in this script.
# Backup = ONE consistent copy of /data made with sqlite3 ".backup" (official method) + plain copy of the other files;
# the previous backup is deleted only after a successful update. Secrets stay in pass_web.env on the QNAP (never printed).
set -uo pipefail

export PATH=/share/CACHEDEV2_DATA/.qpkg/container-station/bin:$PATH

# All environment-specific values live in pass_web.conf (next to this script). Variables already set win (used by tests).
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
. "${PW_CONF:-$SCRIPT_DIR/pass_web.conf}" || { echo "RESULT=ABORTED cannot read pass_web.conf"; exit 1; }
export DOCKER_CONFIG=${DOCKER_CONFIG:-$PW_ROOT_DIR/.docker}
mkdir -p "$DOCKER_CONFIG"

ROOT_DIR=$PW_ROOT_DIR
BACKUP_DIR=${PW_BACKUP_DIR:-$ROOT_DIR/backups}
FLAG_FILE=${PW_FLAG:-$ROOT_DIR/rollback_flag_vaultwarden}
LOG_DIR=$ROOT_DIR/logs
CONTAINER=$PW_CONTAINER
VOLUME=$PW_VOLUME
PROJECT=$PW_PROJECT
COMPOSE_DIR=${PW_COMPOSE_DIR:-$ROOT_DIR/pass_web}
COMPOSE_FILE=$COMPOSE_DIR/docker-compose.yml
EXPECTED_MAC=$(echo "$PW_MAC" | tr 'A-F' 'a-f')
PUBLIC_URL=$PW_PUBLIC_URL
IMAGE=$PW_IMAGE
PREV_TAG=pass-prev
HELPER=$PW_HELPER_IMAGE
HEALTH_RETRIES=${HEALTH_RETRIES:-40}
HEALTH_SLEEP_S=6
MIN_DB_BYTES=500000

MODE=${1:-}
TS=$(date +%Y%m%d_%H%M%S)
LOG_FILE=$LOG_DIR/update_pass_${MODE#--}_$TS.log
mkdir -p "$BACKUP_DIR" "$LOG_DIR"
exec > >(tee -a "$LOG_FILE") 2>&1

log() { echo "[$(date +%H:%M:%S)] $*"; }
ensure_running() { docker start "$CONTAINER" > /dev/null 2>&1; }
die() { log "ERROR: $*"; ensure_running; echo "RESULT=ABORTED $*"; exit 1; }
compose() { docker compose -p "$PROJECT" -f "$COMPOSE_FILE" "$@" 2> >(grep -v "attribute .version. is obsolete" >&2); }

compose_tag() { grep -m1 "image: $IMAGE:" "$COMPOSE_FILE" | sed "s#.*$IMAGE:##" | tr -d ' \r'; }
set_compose_tag() { sed -i "s#\(image: $IMAGE:\).*#\1$1#" "$COMPOSE_FILE"; }

health_of() { docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}nohealth{{end}}' "$CONTAINER" 2>/dev/null || echo missing; }
version_of() { docker exec "$CONTAINER" sh -c 'curl -s -m 8 http://127.0.0.1:80/api/version' 2>/dev/null | tr -d '"'; }
image_version() { docker image inspect "$1" --format '{{index .Config.Labels "org.opencontainers.image.version"}}' 2>/dev/null; }

hrun() { # docker run of the sqlite helper with a hard time limit (a stuck sqlite must never hang an update)
  if command -v timeout > /dev/null 2>&1; then timeout 180 docker run --rm "$@"; else docker run --rm "$@"; fi
}

sql() { # $1 = db dir on host volume path (via helper), $2 = query
  hrun -v "$1":/d "$HELPER" sqlite3 /d/db.sqlite3 "$2" 2>/dev/null
}
counts() { # echoes "users/ciphers/orgs" from a copy dir ($1) or from the live volume (-v name)
  hrun -v "$1":/d "$HELPER" sh -c 'echo "$(sqlite3 /d/db.sqlite3 "select count(*) from users")/$(sqlite3 /d/db.sqlite3 "select count(*) from ciphers")/$(sqlite3 /d/db.sqlite3 "select count(*) from organizations")"' 2>/dev/null
}

wait_healthy() { # $1 = optional expected version
  local i h v alive pub
  for i in $(seq 1 "$HEALTH_RETRIES"); do
    h=$(health_of); v=$(version_of)
    alive=$(docker exec "$CONTAINER" sh -c 'curl -s -m 8 -o /dev/null -w "%{http_code}" http://127.0.0.1:80/alive' 2>/dev/null)
    pub=skip
    if [ "${PW_SKIP_PUBLIC:-0}" != 1 ]; then pub=$(curl -s -m 20 -o /dev/null -w '%{http_code}' "$PUBLIC_URL" 2>/dev/null); fi
    log "health try $i/$HEALTH_RETRIES: health=$h version=$v alive=$alive public=$pub"
    if [ "$h" = healthy ] && [ "$alive" = 200 ] && { [ "$pub" = 200 ] || [ "$pub" = skip ]; } \
       && { [ -z "${1:-}" ] || [ "$v" = "$1" ]; }; then return 0; fi
    sleep "$HEALTH_SLEEP_S"
  done
  return 1
}

check_network() {
  local macs; macs=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.MacAddress}} {{end}}' "$CONTAINER" | tr 'A-F' 'a-f')
  case "$macs" in *"$EXPECTED_MAC"*) return 0 ;; *) log "MAC mismatch: want $EXPECTED_MAC got $macs"; return 1 ;; esac
}

make_backup() { # $1 = target dir ; consistent sqlite copy + other files, verified
  local t=$1; mkdir -p "$t/data"
  hrun -v "$VOLUME":/data -v "$t/data":/out "$HELPER" sh -c '
      sqlite3 /data/db.sqlite3 ".backup /out/db.sqlite3" &&
      for f in rsa_key.pem rsa_key.der rsa_key.pub.der; do [ -f /data/$f ] && cp -p /data/$f /out/; done
      for d in attachments sends; do [ -d /data/$d ] && cp -a /data/$d /out/; done; true' || die "backup copy failed"
  local size; size=$(stat -c %s "$t/data/db.sqlite3" 2>/dev/null || echo 0)
  [ "$size" -gt "$MIN_DB_BYTES" ] || die "backup DB suspiciously small ($size B)"
  [ "$(hrun -v "$t/data":/d "$HELPER" sqlite3 /d/db.sqlite3 'pragma integrity_check' 2>/dev/null)" = ok ] || die "backup integrity_check failed"
  [ -f "$t/data/rsa_key.pem" ] || die "backup lacks rsa_key.pem"
  BACKUP_COUNTS=$(counts "$t/data"); log "backup OK ($((size / 1024)) KB db) users/ciphers/orgs=$BACKUP_COUNTS"
}

restore_backup() { # $1 = backup dir ; restores DB + keys + attachments/sends into the volume (container must be stopped)
  hrun -v "$VOLUME":/data -v "$1/data":/in:ro "$HELPER" sh -c '
      rm -f /data/db.sqlite3 /data/db.sqlite3-wal /data/db.sqlite3-shm &&
      cp -p /in/db.sqlite3 /data/db.sqlite3 &&
      for f in rsa_key.pem rsa_key.der rsa_key.pub.der; do [ -f /in/$f ] && cp -p /in/$f /data/; done
      for d in attachments sends; do [ -d /in/$d ] && cp -a /in/$d/. /data/$d/ 2>/dev/null; done; true'
}

keep_only_newest_backup() { local d; for d in "$BACKUP_DIR"/backup_pass_*; do [ -e "$d" ] && [ "$d" != "$1" ] && rm -rf "$d"; done; }

rollback() { # $1 = backup dir
  echo "$(date '+%F %T')" > "$FLAG_FILE"
  log "FAILED verification - rolling back image and data"
  compose stop > /dev/null 2>&1; docker stop -t 30 "$CONTAINER" > /dev/null 2>&1
  docker tag "$IMAGE:$PREV_TAG" "$IMAGE:$CUR_TAG" && set_compose_tag "$CUR_TAG"
  if restore_backup "$1"; then
    compose up -d --force-recreate > /dev/null 2>&1
    HEALTH_RETRIES=40   # rollback always gets the full patience, whatever the caller set
    if wait_healthy && check_network; then log "ROLLBACK OK (backup kept in $1)"; echo "RESULT=ROLLED_BACK"
    else log "ROLLBACK: service unhealthy (backup in $1)"; echo "RESULT=BROKEN"; fi
  else
    log "DATA RESTORE FAILED - manual intervention (backup in $1)"; echo "RESULT=BROKEN"
  fi
  exit 2
}

adopt_existing() { # container created by hand (docker run) -> keep it as <name>_old (stopped, no auto-restart) so compose can take the name
  local proj; proj=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$CONTAINER" 2>/dev/null)
  if [ "$proj" != "$PROJECT" ]; then
    docker rm -f "${CONTAINER}_old" > /dev/null 2>&1
    docker update --restart=no "$CONTAINER" > /dev/null 2>&1
    docker rename "$CONTAINER" "${CONTAINER}_old" || die "cannot rename old container"
    OLD_KEPT=1; log "old hand-made container kept as ${CONTAINER}_old (stopped)"
  fi
}

apply() { # $1 = backup dir, $2 = expected version or empty
  local backup=$1 want=$2 v_before=$3
  adopt_existing
  log "recreating container from compose"
  compose up -d --force-recreate || log "compose up returned an error"
  if [ "${PW_TEST_SABOTAGE:-0}" = 1 ]; then   # TEST ONLY (never set in production): simulate a bad update that damages data
    log "TEST SABOTAGE: deleting 5 ciphers from the test volume"
    sleep 20; hrun -v "$VOLUME":/d "$HELPER" sqlite3 /d/db.sqlite3 "delete from ciphers where rowid in (select rowid from ciphers limit 5)"
  fi
  if wait_healthy "$want" && check_network; then
    local after; after=$(counts "$VOLUME")
    if [ "$after" = "$BACKUP_COUNTS" ]; then
      log "SUCCESS: vaultwarden $v_before -> $(version_of), users/ciphers/orgs $BACKUP_COUNTS -> $after"
      keep_only_newest_backup "$backup"; docker image prune -f > /dev/null 2>&1
      [ "${OLD_KEPT:-0}" = 1 ] && docker rm -f "${CONTAINER}_old" > /dev/null 2>&1 && log "removed ${CONTAINER}_old"
      echo "RESULT=OK vaultwarden_version=$(version_of) (was $v_before)"; exit 0
    fi
    log "data counts differ: before=$BACKUP_COUNTS after=$after"
  fi
  rollback "$backup"
}

# ---------------------------------------------------------------- main
[ -f "$COMPOSE_FILE" ] || die "compose file not found: $COMPOSE_FILE"
compose config -q || die "compose file invalid"
docker inspect "$CONTAINER" > /dev/null 2>&1 || die "container $CONTAINER not found"
wait_healthy || die "$CONTAINER is unhealthy BEFORE update - aborting"
v_before=$(version_of)
log "current: vaultwarden=$v_before"

case "$MODE" in
  vaultwarden)
    old_id=$(docker inspect -f '{{.Image}}' "$CONTAINER")
    TARGET=${2:-latest}
    CUR_TAG=$(compose_tag); [ -n "$CUR_TAG" ] || die "cannot read current tag from compose"
    log "pulling $IMAGE:$TARGET (compose now pins: $CUR_TAG)"
    docker pull "$IMAGE:$TARGET" > /dev/null || die "pull failed"
    new_id=$(docker image inspect "$IMAGE:$TARGET" --format '{{.Id}}')
    want=$(image_version "$IMAGE:$TARGET"); log "new image $new_id version=$want (running: $old_id)"
    if [ "$new_id" = "$old_id" ] && [ "${FORCE:-0}" != 1 ]; then
      [ "$TARGET" = "$CUR_TAG" ] || { set_compose_tag "$TARGET"; log "same image - only pinned compose tag $CUR_TAG -> $TARGET (no restart)"; }
      log "nothing to do"; echo "RESULT=UP_TO_DATE"; exit 0
    fi
    backup=$BACKUP_DIR/backup_pass_$TS
    docker tag "$old_id" "$IMAGE:$PREV_TAG" || die "cannot tag previous image"
    log "stopping container for a consistent backup"
    docker stop -t 30 "$CONTAINER" > /dev/null || die "cannot stop container"
    make_backup "$backup"
    set_compose_tag "$TARGET"
    apply "$backup" "$want" "$v_before" ;;
  --adopt)
    CUR_TAG=$(compose_tag)
    backup=$BACKUP_DIR/backup_pass_$TS
    docker stop -t 30 "$CONTAINER" > /dev/null || die "cannot stop container"
    make_backup "$backup"
    apply "$backup" "" "$v_before" ;;
  *) die "usage: $0 vaultwarden | --adopt" ;;
esac
