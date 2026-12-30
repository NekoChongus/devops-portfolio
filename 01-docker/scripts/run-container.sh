#!/bin/bash
# ---------------------------------------------------------------------------
# run-container.sh - run the Flask image and a MySQL 8.0 container manually
#                    on a user-defined Docker bridge network.
#
# This is the "no Compose" path. It teaches the primitives Compose normally
# hides: network creation, container DNS, volumes, env vars, health checks and
# port publishing.
#
# Prerequisites:
#   1. cp .env.example .env   and fill in real values
#   2. bash scripts/build-image.sh
#
# Usage:
#   bash scripts/run-container.sh
#
# What it starts (names can be overridden with env vars):
#   network     flask-net
#   volume      flask-mysql-data   (MySQL data - survives container removal)
#   container   mysql-db           (mysql:8.0, port 3306 NOT published)
#   container   flask-app          (built image, published on APP_PORT -> 5000)
#
# Do not run this and the Compose stack at the same time: both publish the same
# host port (APP_PORT, default 5000).
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${ENV_FILE:-${PROJECT_ROOT}/.env}"

log()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '\033[1;32m[ok]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*"; }
die()  { printf '\n\033[1;31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# load_env - read KEY=VALUE lines from a .env file without executing it.
#
# The values are exported so Docker CLI flags like "-e MYSQL_USER" (with no
# value) can pick them up, and so they are visible to the checks below.
# This is safer than "source .env", which would execute arbitrary shell code
# if the file ever contained it.
# ---------------------------------------------------------------------------
load_env() {
  local file="$1" line key value
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"                                   # tolerate CRLF files
    [[ -z "${line}" || "${line}" =~ ^[[:space:]]*# ]] && continue
    [[ "${line}" == *"="* ]] || continue
    key="${line%%=*}"
    value="${line#*=}"
    key="${key//[[:space:]]/}"
    [[ "${key}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    # Strip one pair of matching quotes, if present.
    if [[ "${value}" =~ ^\'(.*)\'$ ]]; then
      value="${BASH_REMATCH[1]}"
    elif [[ "${value}" =~ ^\"(.*)\"$ ]]; then
      value="${BASH_REMATCH[1]}"
    fi
    export "${key}=${value}"
  done < "${file}"
}

# ---------------------------------------------------------------------------
# 1. Checks
# ---------------------------------------------------------------------------
if ! command -v docker >/dev/null 2>&1; then
  die "docker is not installed. Run: sudo bash scripts/install-docker.sh"
fi

if ! docker info >/dev/null 2>&1; then
  die "Cannot talk to the Docker daemon. Is it running? Do you have permission?
       - sudo systemctl status docker
       - or run this script with sudo / after rejoining the docker group."
fi

if [[ ! -f "${ENV_FILE}" ]]; then
  die "Missing ${ENV_FILE}.
       Create it first:  cp .env.example .env   then edit the placeholder values."
fi

load_env "${ENV_FILE}"

IMAGE_NAME="${IMAGE_NAME:-flask-mysql-app}"
IMAGE_TAG="${IMAGE_TAG:-1.0.0}"
APP_PORT="${APP_PORT:-5000}"
MYSQL_IMAGE="${MYSQL_IMAGE:-mysql:8.0}"
NETWORK="${NETWORK:-flask-net}"
VOLUME="${VOLUME:-flask-mysql-data}"
MYSQL_CONTAINER="${MYSQL_CONTAINER:-mysql-db}"
APP_CONTAINER="${APP_CONTAINER:-flask-app}"

missing=0
for var in MYSQL_ROOT_PASSWORD MYSQL_DB MYSQL_USER MYSQL_PASSWORD; do
  if [[ -z "${!var:-}" ]]; then
    printf '\033[1;31m[fail]\033[0m %s is not set in %s\n' "${var}" "${ENV_FILE}" >&2
    missing=1
  fi
done
if [[ "${missing}" -ne 0 ]]; then
  die "Fill in the missing values in ${ENV_FILE} (see .env.example)."
fi

for var in MYSQL_ROOT_PASSWORD MYSQL_DB MYSQL_USER MYSQL_PASSWORD; do
  case "${!var}" in
    replace_with_*|change-me*)
      die "${var} still contains the placeholder from .env.example. Edit ${ENV_FILE} first."
      ;;
  esac
done

if ! docker image inspect "${IMAGE_NAME}:${IMAGE_TAG}" >/dev/null 2>&1; then
  die "Image ${IMAGE_NAME}:${IMAGE_TAG} not found. Build it first: bash scripts/build-image.sh"
fi

# ---------------------------------------------------------------------------
# 2. User-defined bridge network
#
# Containers on the default "bridge" network cannot resolve each other by
# name. On a user-defined network, Docker runs an embedded DNS server, so
# "mysql-db" resolves to the MySQL container's IP. This is what makes
# MYSQL_HOST=mysql-db work.
# ---------------------------------------------------------------------------
log "Network: ${NETWORK}"
if docker network inspect "${NETWORK}" >/dev/null 2>&1; then
  ok "Network already exists - reusing it"
else
  docker network create --driver bridge "${NETWORK}" >/dev/null
  ok "Created user-defined bridge network '${NETWORK}'"
fi

# ---------------------------------------------------------------------------
# 3. MySQL container
#
# - no "-p": port 3306 is NOT published on the EC2 host, so the database is
#   not reachable from the internet. Only containers on ${NETWORK} can reach it.
# - "-v ${VOLUME}:/var/lib/mysql": database files live in a named volume, so
#   removing the container does not delete the data.
# - the health check uses mysqladmin ping inside the container.
# ---------------------------------------------------------------------------
log "MySQL container: ${MYSQL_CONTAINER} (${MYSQL_IMAGE})"

if docker container inspect "${MYSQL_CONTAINER}" >/dev/null 2>&1; then
  info "Container '${MYSQL_CONTAINER}' already exists - reusing it."
  info "Its data, credentials and environment are whatever it was first created with."
  if ! docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{println $k}}{{end}}' "${MYSQL_CONTAINER}" | grep -qx "${NETWORK}"; then
    docker network connect "${NETWORK}" "${MYSQL_CONTAINER}"
    ok "Connected existing MySQL container to network '${NETWORK}'"
  fi
  if [[ "$(docker inspect -f '{{.State.Running}}' "${MYSQL_CONTAINER}")" != "true" ]]; then
    docker start "${MYSQL_CONTAINER}" >/dev/null
    ok "Started existing MySQL container"
  else
    ok "Existing MySQL container is already running"
  fi
else
  docker run -d \
    --name "${MYSQL_CONTAINER}" \
    --network "${NETWORK}" \
    --restart unless-stopped \
    -e MYSQL_ROOT_PASSWORD="${MYSQL_ROOT_PASSWORD}" \
    -e MYSQL_DATABASE="${MYSQL_DB}" \
    -e MYSQL_USER="${MYSQL_USER}" \
    -e MYSQL_PASSWORD="${MYSQL_PASSWORD}" \
    -v "${VOLUME}:/var/lib/mysql" \
    --health-cmd 'mysqladmin ping -h 127.0.0.1 -u root -p"$MYSQL_ROOT_PASSWORD" --silent' \
    --health-interval 10s \
    --health-timeout 5s \
    --health-retries 10 \
    --health-start-period 30s \
    "${MYSQL_IMAGE}" >/dev/null
  ok "Created MySQL container '${MYSQL_CONTAINER}'"
fi

# ---------------------------------------------------------------------------
# 4. Wait for MySQL to report healthy before starting Flask
# ---------------------------------------------------------------------------
log "Waiting for MySQL to become healthy (first start can take 30-60s)"

deadline=$(( SECONDS + 180 ))
while true; do
  status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${MYSQL_CONTAINER}" 2>/dev/null || echo missing)"
  if [[ "${status}" == "healthy" ]]; then
    ok "MySQL is healthy"
    break
  fi
  if [[ "${status}" == "unhealthy" ]]; then
    docker logs --tail 40 "${MYSQL_CONTAINER}" || true
    die "MySQL reported unhealthy. Read the logs above and TROUBLESHOOTING.md."
  fi
  if (( SECONDS >= deadline )); then
    docker logs --tail 40 "${MYSQL_CONTAINER}" || true
    die "MySQL was not healthy after 180s. Read the logs above and TROUBLESHOOTING.md."
  fi
  sleep 3
done

# ---------------------------------------------------------------------------
# 5. Flask container
#
# - MYSQL_HOST is the MySQL container name: on a user-defined network, the
#   container name is the DNS name. "localhost" would point at flask-app itself.
# - -p ${APP_PORT}:5000 publishes container port 5000 on the host.
# ---------------------------------------------------------------------------
log "Flask container: ${APP_CONTAINER} (${IMAGE_NAME}:${IMAGE_TAG})"

if docker container inspect "${APP_CONTAINER}" >/dev/null 2>&1; then
  info "Removing previous '${APP_CONTAINER}' container (the app container is stateless)"
  docker rm -f "${APP_CONTAINER}" >/dev/null
fi

if ! docker run -d \
  --name "${APP_CONTAINER}" \
  --network "${NETWORK}" \
  --restart unless-stopped \
  -p "${APP_PORT}:5000" \
  -e MYSQL_HOST="${MYSQL_CONTAINER}" \
  -e MYSQL_PORT="3306" \
  -e MYSQL_USER="${MYSQL_USER}" \
  -e MYSQL_PASSWORD="${MYSQL_PASSWORD}" \
  -e MYSQL_DB="${MYSQL_DB}" \
  "${IMAGE_NAME}:${IMAGE_TAG}" >/dev/null; then
  die "docker run failed.
       If the error says 'port is already allocated', free TCP ${APP_PORT}
       (another container or a host process is using it) or set APP_PORT=5001 in .env."
fi
ok "Created Flask container '${APP_CONTAINER}'"

# ---------------------------------------------------------------------------
# 6. Wait for the Flask health check
# ---------------------------------------------------------------------------
log "Waiting for the Flask app to become healthy"

deadline=$(( SECONDS + 90 ))
while true; do
  status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${APP_CONTAINER}" 2>/dev/null || echo missing)"
  if [[ "${status}" == "healthy" ]]; then
    ok "Flask app is healthy"
    break
  fi
  if [[ "${status}" == "unhealthy" ]]; then
    docker logs --tail 50 "${APP_CONTAINER}" || true
    die "Flask container reported unhealthy. Read the logs above and TROUBLESHOOTING.md."
  fi
  if (( SECONDS >= deadline )); then
    docker logs --tail 50 "${APP_CONTAINER}" || true
    die "Flask container was not healthy after 90s. Read the logs above and TROUBLESHOOTING.md."
  fi
  sleep 3
done

if command -v curl >/dev/null 2>&1; then
  if health="$(curl -fsS --max-time 5 "http://127.0.0.1:${APP_PORT}/health" 2>/dev/null)"; then
    ok "GET http://127.0.0.1:${APP_PORT}/health -> ${health}"
  else
    warn "curl could not reach http://127.0.0.1:${APP_PORT}/health - check 'docker logs ${APP_CONTAINER}'"
  fi
fi

# ---------------------------------------------------------------------------
# 7. Summary
# ---------------------------------------------------------------------------
log "Manual deployment is up"
docker ps --filter "name=${APP_CONTAINER}" --filter "name=${MYSQL_CONTAINER}" \
  --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'

cat <<EOF

    Open the app:
      On this machine : http://localhost:${APP_PORT}
      On EC2          : http://<EC2_PUBLIC_IP>:${APP_PORT}   (security group must allow TCP ${APP_PORT})

    Useful commands:
      docker logs -f ${APP_CONTAINER}
      docker logs ${MYSQL_CONTAINER}
      docker exec -it ${MYSQL_CONTAINER} mysql -u root -p
      docker exec -it ${APP_CONTAINER} sh

    Stop and remove what this script created (MySQL data volume is kept):
      bash scripts/cleanup.sh

    Remove everything including the database volume (DESTRUCTIVE):
      bash scripts/cleanup.sh --volumes
EOF
