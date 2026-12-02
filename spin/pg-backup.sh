#!/usr/bin/env bash
# pg-backup — dump Postgres databases running in Docker Swarm or plain Docker/Compose to S3/R2.
#
# Usage:
#   pg-backup                   back up using $CONFIG_DIR/.env
#   pg-backup <app>             back up one app (reads $CONFIG_DIR/<app>.env)
#   pg-backup /path/to/app.env  back up using a specific env file
#   pg-backup --all             back up every env file in $CONFIG_DIR (.env and *.env)
#
# Config dir defaults to /etc/pg-backup (override with PG_BACKUP_CONFIG_DIR).
#
# Env file keys:
#   PG_MODE        (optional) how to find the Postgres container:
#                    swarm  - PG_SERVICE is a Swarm service name (e.g. pulfra_postgres)
#                    docker - PG_SERVICE is a container name or Compose service name (e.g. postgres)
#                    auto   - try swarm, then docker (default)
#   PG_SERVICE     (required) Swarm service name or container name, depending on PG_MODE
#   S3_URI         (required) destination prefix, e.g. s3://app-backups/pulfra/postgres
#   APP_NAME       (optional) name used in logs and backup filenames. Defaults to the env
#                  file's name (pulfra.env -> pulfra); for a plain .env file it defaults to
#                  the last part of S3_URI (s3://bucket/pulfra -> pulfra)
#   DB_NAME        (optional) defaults to the container's POSTGRES_DB
#   DB_USER        (optional) defaults to the container's POSTGRES_USER
#   DB_PASSWORD    (optional) only needed if the container requires a password and doesn't
#                  have POSTGRES_PASSWORD / POSTGRES_PASSWORD_FILE set in its environment
#   AWS_PROFILE    (optional) AWS CLI profile to use for this app
#   HEARTBEAT_URL  (optional) pinged on success; "<url>/fail" pinged on failure (healthchecks.io style)
#   PG_DUMP_ARGS   (optional) extra pg_dump arguments, e.g. "--exclude-table-data=telescope_*"
#
# The R2/S3 endpoint and credentials come from the AWS CLI config (/root/.aws/config, /root/.aws/credentials).

set -uo pipefail

CONFIG_DIR="${PG_BACKUP_CONFIG_DIR:-/etc/pg-backup}"
LOCK_FILE="${PG_BACKUP_LOCK:-/var/lock/pg-backup.lock}"

log() { printf '%s [%s] %s\n' "$(date -u +%FT%TZ)" "${APP:-pg-backup}" "$*"; }

backup_one() (
  # Runs in a subshell so one app's settings never leak into the next.
  set -uo pipefail
  env_file="$1"

  APP_NAME="" PG_MODE="" PG_SERVICE="" S3_URI="" DB_NAME="" DB_USER="" DB_PASSWORD="" HEARTBEAT_URL="" PG_DUMP_ARGS=""
  set -a
  # shellcheck disable=SC1090
  source "$env_file"
  set +a

  # Name for logs and backup files: APP_NAME, else the file name, else the end of S3_URI.
  APP="$APP_NAME"
  if [[ -z "$APP" ]]; then
    APP="$(basename "$env_file")"; APP="${APP%.env}"
  fi
  if [[ -z "$APP" ]]; then
    APP="${S3_URI%/}"; APP="${APP##*/}"
  fi
  APP="${APP:-backup}"

  ping() { [[ -n "$HEARTBEAT_URL" ]] && curl -fsS -m 10 --retry 3 "$1" >/dev/null 2>&1 || true; }
  fail() { log "FAILED: $*"; ping "${HEARTBEAT_URL%/}/fail"; exit 1; }

  [[ -n "$PG_SERVICE" ]] || fail "PG_SERVICE not set in $env_file"
  [[ -n "$S3_URI" ]]     || fail "S3_URI not set in $env_file"

  PG_MODE="${PG_MODE:-auto}"
  PG_MODE="${PG_MODE,,}"

  find_swarm() {
    docker ps -q -f "label=com.docker.swarm.service.name=${PG_SERVICE}" -f status=running | head -n1
  }
  find_docker() {
    # Exact container name first, then a Docker Compose service name.
    local id
    id="$(docker ps -q -f "name=^/?${PG_SERVICE}$" -f status=running | head -n1)"
    [[ -n "$id" ]] || id="$(docker ps -q -f "label=com.docker.compose.service=${PG_SERVICE}" -f status=running | head -n1)"
    printf '%s' "$id"
  }

  case "$PG_MODE" in
    swarm)  cid="$(find_swarm)" ;;
    docker) cid="$(find_docker)" ;;
    auto)   cid="$(find_swarm)"; [[ -n "$cid" ]] || cid="$(find_docker)" ;;
    *)      fail "PG_MODE must be 'swarm', 'docker' or 'auto' (got '${PG_MODE}')" ;;
  esac
  [[ -n "$cid" ]] || fail "no running container for '${PG_SERVICE}' (mode: ${PG_MODE}) on this node"

  ts="$(date -u +%Y-%m-%dT%H%M%SZ)"
  dest="${S3_URI%/}/${APP}-${ts}.dump"
  log "dumping ${PG_SERVICE} (${PG_MODE}) -> ${dest}"
  start=$SECONDS

  # pg_dump runs inside the container over the local socket, defaulting to the
  # container's own user / database / password (official and Bitnami image variables).
  # DB_PASSWORD is passed by name only (-e BK_DB_PASSWORD), so it never shows up in `ps`.
  # (For dumps over ~50 GB, add --expected-size to the aws s3 cp call.)
  export BK_DB_PASSWORD="$DB_PASSWORD"
  if ! docker exec \
        -e "BK_DB_NAME=${DB_NAME}" -e "BK_DB_USER=${DB_USER}" -e "BK_ARGS=${PG_DUMP_ARGS}" \
        -e BK_DB_PASSWORD \
        "$cid" sh -c '
          u="${BK_DB_USER:-${POSTGRES_USER:-${POSTGRESQL_USERNAME:-postgres}}}"
          d="${BK_DB_NAME:-${POSTGRES_DB:-${POSTGRESQL_DATABASE:-$u}}}"
          pw="${BK_DB_PASSWORD:-}"
          if [ -z "$pw" ] && [ -n "${POSTGRES_PASSWORD_FILE:-}" ] && [ -r "$POSTGRES_PASSWORD_FILE" ]; then
            pw="$(cat "$POSTGRES_PASSWORD_FILE")"
          fi
          pw="${pw:-${POSTGRES_PASSWORD:-${POSTGRESQL_PASSWORD:-}}}"
          [ -n "$pw" ] && export PGPASSWORD="$pw"
          # -w: never prompt for a password (fail instead), so cron runs cannot hang.
          exec pg_dump -w -U "$u" -Fc $BK_ARGS "$d"
        ' \
     | aws s3 cp - "$dest" --only-show-errors; then
    fail "pg_dump or upload failed"
  fi

  log "ok in $((SECONDS - start))s"
  ping "$HEARTBEAT_URL"
)

main() {
  [[ $# -le 1 ]] || { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

  command -v docker >/dev/null || { log "docker not found"; exit 1; }
  command -v aws    >/dev/null || { log "aws cli not found (is /snap/bin on PATH?)"; exit 1; }

  # Prevent overlapping runs (e.g. a slow backup still going when cron fires again).
  exec 9>"$LOCK_FILE"
  flock -n 9 || { log "another pg-backup is already running"; exit 1; }

  local files=()
  case "${1:-}" in
    "")        files=("$CONFIG_DIR/.env") ;;
    -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --all)     shopt -s nullglob dotglob; files=("$CONFIG_DIR"/*.env); shopt -u dotglob ;;
    */*|*.env) files=("$1") ;;
    *)         files=("$CONFIG_DIR/$1.env") ;;
  esac
  [[ ${#files[@]} -gt 0 ]] || { log "no env files found in $CONFIG_DIR"; exit 1; }

  local failed=0
  for f in "${files[@]}"; do
    [[ -r "$f" ]] || { log "cannot read $f"; failed=$((failed + 1)); continue; }
    backup_one "$f" || failed=$((failed + 1))
  done

  if [[ $failed -gt 0 ]]; then log "$failed backup(s) failed"; exit 1; fi
}

main "$@"
