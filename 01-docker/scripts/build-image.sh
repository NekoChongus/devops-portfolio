#!/bin/bash
# ---------------------------------------------------------------------------
# build-image.sh - build the Flask application image.
#
# Usage:
#   bash scripts/build-image.sh
#   IMAGE_NAME=myuser/flask-mysql-app IMAGE_TAG=1.0.1 bash scripts/build-image.sh
#
# Defaults:
#   IMAGE_NAME=flask-mysql-app
#   IMAGE_TAG=1.0.0
#
# The image name and tag are configurable so the same script can build a local
# image or a Docker Hub / future Kubernetes-ready image without editing the
# file. The Dockerfile itself stays in the project root and is reused as-is.
# ---------------------------------------------------------------------------
set -euo pipefail

IMAGE_NAME="${IMAGE_NAME:-flask-mysql-app}"
IMAGE_TAG="${IMAGE_TAG:-1.0.0}"

# Resolve the project root from this script's location, so the script works
# whether it is called from the project root or from inside scripts/.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

log()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ok]\033[0m %s\n' "$*"; }
die()  { printf '\n\033[1;31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------
if ! command -v docker >/dev/null 2>&1; then
  die "docker is not installed. Run: sudo bash scripts/install-docker.sh"
fi

if ! docker info >/dev/null 2>&1; then
  die "Cannot talk to the Docker daemon. Is it running? Do you have permission?
       - On EC2 first check: sudo systemctl status docker
       - If you are not in the docker group, either log out/in after
         install-docker.sh or run this script with sudo."
fi

for required in Dockerfile requirements.txt app.py templates/index.html; do
  if [[ ! -f "${PROJECT_ROOT}/${required}" ]]; then
    die "Missing ${PROJECT_ROOT}/${required}. Run this script from a complete copy of the project."
  fi
done

# ---------------------------------------------------------------------------
# Build
#
# -t  names the image as name:tag
# -f  path to the Dockerfile
# last argument is the build context (the project root) - everything the
# Dockerfile COPYs must live inside it.
# ---------------------------------------------------------------------------
log "Building ${IMAGE_NAME}:${IMAGE_TAG} from ${PROJECT_ROOT}"
docker build \
  -t "${IMAGE_NAME}:${IMAGE_TAG}" \
  -f "${PROJECT_ROOT}/Dockerfile" \
  "${PROJECT_ROOT}"

# ---------------------------------------------------------------------------
# Verify the image exists and show its basic facts
# ---------------------------------------------------------------------------
if ! docker image inspect "${IMAGE_NAME}:${IMAGE_TAG}" >/dev/null 2>&1; then
  die "Build finished but ${IMAGE_NAME}:${IMAGE_TAG} was not found. Check the build output above."
fi

SIZE_BYTES="$(docker image inspect "${IMAGE_NAME}:${IMAGE_TAG}" --format '{{.Size}}')"
SIZE_MB=$(( SIZE_BYTES / 1024 / 1024 ))

ok "Built ${IMAGE_NAME}:${IMAGE_TAG} (${SIZE_MB} MB compressed)"
echo
docker images "${IMAGE_NAME}" --format 'table {{.Repository}}\t{{.Tag}}\t{{.ID}}\t{{.Size}}\t{{.CreatedSince}}'

cat <<EOF

    Next steps (pick ONE workflow):
      A) Docker Compose (recommended for the full stack):
           cp .env.example .env    # skip if .env already exists
           docker compose up -d --build

      B) Two standalone containers (manual networking practice):
           bash scripts/run-container.sh

    Tagging reminder: use a new IMAGE_TAG for every meaningful change, e.g.
      IMAGE_TAG=1.0.1 bash scripts/build-image.sh
EOF
