#!/bin/bash
# ---------------------------------------------------------------------------
# cleanup.sh - stop and remove what this project started.
#
# By default this removes:
#   - standalone containers  flask-app and mysql-db   (if they exist)
#   - standalone network     flask-net                (if it exists)
#   - any Compose stack      docker compose down      (containers + network)
#
# It KEEPS (unless you ask otherwise):
#   - the MySQL data volume  flask-mysql-data  (and the Compose volume)
#   - the built image        flask-mysql-app:1.0.0
#
# Usage:
#   bash scripts/cleanup.sh                 # safe: keeps database data and image
#   bash scripts/cleanup.sh --volumes       # DESTRUCTIVE: deletes MySQL data
#   bash scripts/cleanup.sh --images        # also removes the built image
#   bash scripts/cleanup.sh --volumes --images --yes   # non-interactive
#
# Options:
#   --volumes       also delete the MySQL data volumes. All messages are lost.
#   --images        also remove the application image.
#   --yes, -y       do not ask for confirmation before destructive actions.
#   -h, --help      show this help.
#
# The script only ever touches the names used by this project. It never runs
# "docker system prune" or removes unrelated containers, images or volumes.
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${ENV_FILE:-${PROJECT_ROOT}/.env}"

WITH_VOLUMES=0
WITH_IMAGES=0
ASSUME_YES=0

log()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '\033[1;32m[ok]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*"; }
die()  { printf '\n\033[1;31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  # Print the comment block at the top of this file (skip shebang and the
  # first separator line; stop at the separator that closes the header).
  awk 'NR < 3 { next } /^# ---/ { exit } { sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"
}

for arg in "$@"; do
  case "${arg}" in
    --volumes)  WITH_VOLUMES=1 ;;
    --images)   WITH_IMAGES=1 ;;
    --yes|-y)   ASSUME_YES=1 ;;
    -h|--help)  usage; exit 0 ;;
    *) die "Unknown option '${arg}'. Try: bash scripts/cleanup.sh --help" ;;
  esac
done

if ! command -v docker >/dev/null 2>&1; then
  die "docker is not installed."
fi
if ! docker info >/dev/null 2>&1; then
  die "Cannot talk to the Docker daemon. Is it running? Do you need sudo?"
fi

# Same safe env loader as run-container.sh: read KEY=VALUE without executing.
load_env() {
  local file="$1" line key value
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ -z "${line}" || "${line}" =~ ^[[:space:]]*# ]] && continue
    [[ "${line}" == *"="* ]] || continue
    key="${line%%=*}"
    value="${line#*=}"
    key="${key//[[:space:]]/}"
    [[ "${key}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    if [[ "${value}" =~ ^\'(.*)\'$ ]]; then
      value="${BASH_REMATCH[1]}"
    elif [[ "${value}" =~ ^\"(.*)\"$ ]]; then
      value="${BASH_REMATCH[1]}"
    fi
    export "${key}=${value}"
  done < "${file}"
}

if [[ -f "${ENV_FILE}" ]]; then
  load_env "${ENV_FILE}"
fi

IMAGE_NAME="${IMAGE_NAME:-flask-mysql-app}"
IMAGE_TAG="${IMAGE_TAG:-1.0.0}"
APP_CONTAINER="${APP_CONTAINER:-flask-app}"
MYSQL_CONTAINER="${MYSQL_CONTAINER:-mysql-db}"
NETWORK="${NETWORK:-flask-net}"
VOLUME="${VOLUME:-flask-mysql-data}"

# ---------------------------------------------------------------------------
# Confirmation for destructive options
# ---------------------------------------------------------------------------
if (( WITH_VOLUMES || WITH_IMAGES )); then
  warn "Destructive cleanup requested:"
  if (( WITH_VOLUMES )); then
    warn "  - MySQL data volume(s) will be DELETED. Every stored message is lost."
  fi
  if (( WITH_IMAGES )); then
    warn "  - image ${IMAGE_NAME}:${IMAGE_TAG} will be removed (rebuild with build-image.sh)."
  fi
  if (( ! ASSUME_YES )); then
    read -r -p "Type 'yes' to continue: " answer || answer=""
    if [[ "${answer}" != "yes" ]]; then
      die "Aborted. Nothing was removed."
    fi
  fi
fi

# ---------------------------------------------------------------------------
# Helper functions
# ---------------------------------------------------------------------------
remove_container() {
  local name="$1"
  if docker container inspect "${name}" >/dev/null 2>&1; then
    docker rm -f "${name}" >/dev/null
    ok "Removed container '${name}'"
  else
    info "Container '${name}' not present"
  fi
}

# ---------------------------------------------------------------------------
# 1. Standalone containers from scripts/run-container.sh
# ---------------------------------------------------------------------------
log "Removing standalone containers"
remove_container "${APP_CONTAINER}"
remove_container "${MYSQL_CONTAINER}"

# ---------------------------------------------------------------------------
# 2. Standalone network
# ---------------------------------------------------------------------------
log "Removing standalone network"
if docker network inspect "${NETWORK}" >/dev/null 2>&1; then
  if docker network rm "${NETWORK}" >/dev/null 2>&1; then
    ok "Removed network '${NETWORK}'"
  else
    warn "Could not remove network '${NETWORK}' - it may still have containers attached."
    info "Check with: docker network inspect ${NETWORK}"
  fi
else
  info "Network '${NETWORK}' not present"
fi

# ---------------------------------------------------------------------------
# 3. Compose stack (if Compose is installed and this project was ever started)
#
# Compose needs the MYSQL_* variables to interpolate docker-compose.yml even
# for "down". If .env is missing we pass harmless placeholders for this call
# only, so "down" can still remove a stack that was started earlier.
# ---------------------------------------------------------------------------
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  log "Removing Compose stack (if one is running)"
  compose_args=(down --remove-orphans)
  if (( WITH_VOLUMES )); then
    # -v tells Compose to delete its named volumes as well.
    compose_args+=(-v)
  fi
  if ( cd "${PROJECT_ROOT}" && \
       MYSQL_ROOT_PASSWORD="${MYSQL_ROOT_PASSWORD:-placeholder}" \
       MYSQL_DB="${MYSQL_DB:-placeholder}" \
       MYSQL_USER="${MYSQL_USER:-placeholder}" \
       MYSQL_PASSWORD="${MYSQL_PASSWORD:-placeholder}" \
       docker compose "${compose_args[@]}" ); then
    ok "Compose: docker compose ${compose_args[*]} finished"
  else
    warn "docker compose down reported an error (the stack may simply not have been running)."
  fi
else
  info "Docker Compose plugin not found - skipping Compose cleanup"
fi

# ---------------------------------------------------------------------------
# 4. Optional: named volume from the standalone workflow
# ---------------------------------------------------------------------------
if (( WITH_VOLUMES )); then
  log "Removing standalone data volume"
  if docker volume inspect "${VOLUME}" >/dev/null 2>&1; then
    docker volume rm "${VOLUME}" >/dev/null
    ok "Removed volume '${VOLUME}' (database data deleted)"
  else
    info "Volume '${VOLUME}' not present"
  fi
else
  info "Keeping data volumes. Use --volumes if you really want to delete the database."
fi

# ---------------------------------------------------------------------------
# 5. Optional: application image
# ---------------------------------------------------------------------------
if (( WITH_IMAGES )); then
  log "Removing application image"
  if docker image inspect "${IMAGE_NAME}:${IMAGE_TAG}" >/dev/null 2>&1; then
    docker image rm "${IMAGE_NAME}:${IMAGE_TAG}" >/dev/null
    ok "Removed image '${IMAGE_NAME}:${IMAGE_TAG}'"
  else
    info "Image '${IMAGE_NAME}:${IMAGE_TAG}' not present"
  fi
else
  info "Keeping image '${IMAGE_NAME}:${IMAGE_TAG}'. Use --images to remove it."
fi

log "Cleanup finished"
echo
docker ps -a --filter "name=${APP_CONTAINER}" --filter "name=${MYSQL_CONTAINER}" \
  --format 'table {{.Names}}\t{{.Status}}' || true
