#!/bin/bash
# ---------------------------------------------------------------------------
# install-docker.sh - install Docker Engine + Docker Compose V2 on Ubuntu.
#
# Tested target: Ubuntu 22.04 / 24.04 LTS on EC2 (amd64 or arm64).
#
# What it installs (from Docker's official apt repository):
#   docker-ce              Docker Engine daemon
#   docker-ce-cli          the "docker" command line client
#   containerd.io          container runtime used by the Engine
#   docker-buildx-plugin   modern image builder (BuildKit)
#   docker-compose-plugin  Docker Compose V2 ("docker compose")
#
# Usage:
#   sudo bash scripts/install-docker.sh
#   sudo SKIP_DOCKER_GROUP=1 bash scripts/install-docker.sh   # do not touch groups
#
# The script is safe to re-run: every step checks existing state first.
# ---------------------------------------------------------------------------
set -euo pipefail

# ---------------------------------------------------------------------------
# Small logging helpers
# ---------------------------------------------------------------------------
log()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ok]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*"; }
die()  { printf '\n\033[1;31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Pre-flight checks
# ---------------------------------------------------------------------------
if [[ ${EUID} -ne 0 ]]; then
  die "This script must run as root. Use: sudo bash scripts/install-docker.sh"
fi

if [[ ! -r /etc/os-release ]]; then
  die "Cannot read /etc/os-release. This script targets Ubuntu."
fi

# shellcheck disable=SC1091
. /etc/os-release

if [[ "${ID:-}" != "ubuntu" ]]; then
  die "This script supports Ubuntu only (detected ID='${ID:-unknown}')."
fi

# UBUNTU_CODENAME is the codename Docker's repo uses (e.g. "noble").
# VERSION_CODENAME is a fallback for older releases.
CODENAME="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
if [[ -z "${CODENAME}" ]]; then
  die "Could not determine the Ubuntu codename from /etc/os-release."
fi

ARCH="$(dpkg --print-architecture)"
case "${ARCH}" in
  amd64|arm64) ;;
  *) die "Unsupported architecture '${ARCH}'. Docker publishes amd64 and arm64 packages." ;;
esac

export DEBIAN_FRONTEND=noninteractive

# The dpkg lock is often held by unattended-upgrades on a fresh instance.
# Waiting up to 120s is friendlier than failing immediately.
apt_get() {
  apt-get -o DPkg::Lock::Timeout=120 "$@"
}

log "Preparing Docker installation on Ubuntu ${VERSION_ID:-?} (${CODENAME}/${ARCH})"

# ---------------------------------------------------------------------------
# 1. Base tools: curl and gpg fetch and verify the Docker apt repository key.
# ---------------------------------------------------------------------------
log "Installing prerequisites (ca-certificates, curl, gnupg)"
apt_get update -y
apt_get install -y ca-certificates curl gnupg

# ---------------------------------------------------------------------------
# 2. Remove conflicting packages from Ubuntu's own repositories.
#
# Ubuntu ships docker.io / docker-compose / containerd / runc under different
# package names. Mixing them with Docker's official packages causes version
# conflicts. This block only runs when docker-ce is not already installed, so
# re-running the script on a working Docker host does not disturb it.
# ---------------------------------------------------------------------------
if ! dpkg -s docker-ce >/dev/null 2>&1; then
  log "Removing conflicting distro packages (only those that are installed)"
  for pkg in docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc; do
    if dpkg -s "${pkg}" >/dev/null 2>&1; then
      apt_get remove -y "${pkg}"
      ok "removed ${pkg}"
    fi
  done
else
  info_msg="docker-ce is already installed; leaving existing packages alone."
  printf '    %s\n' "${info_msg}"
fi

# ---------------------------------------------------------------------------
# 3. Add Docker's official apt repository.
#
# The Release.key is stored in /etc/apt/keyrings and referenced by
# "signed-by=" in the sources list, so apt trusts only packages signed for
# Docker's repository.
# ---------------------------------------------------------------------------
log "Configuring Docker's official apt repository"
install -m 0755 -d /etc/apt/keyrings

if [[ -s /etc/apt/keyrings/docker.asc ]]; then
  ok "Docker signing key already present"
else
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  ok "downloaded Docker signing key"
fi
chmod a+r /etc/apt/keyrings/docker.asc

echo "deb [arch=${ARCH} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${CODENAME} stable" \
  > /etc/apt/sources.list.d/docker.list
ok "wrote /etc/apt/sources.list.d/docker.list"

# ---------------------------------------------------------------------------
# 4. Install Docker Engine, CLI, containerd and the Compose V2 plugin.
# ---------------------------------------------------------------------------
log "Installing Docker Engine, CLI, containerd and Compose V2"
apt_get update -y
apt_get install -y \
  docker-ce \
  docker-ce-cli \
  containerd.io \
  docker-buildx-plugin \
  docker-compose-plugin

# ---------------------------------------------------------------------------
# 5. Enable and start the daemon, then verify it is really running.
#
# "enable" makes Docker start at boot; "--now" starts it immediately.
# ---------------------------------------------------------------------------
log "Enabling and starting the Docker service"
systemctl enable --now docker

if ! systemctl is-active --quiet docker; then
  die "Docker service is not active. Inspect it with: sudo journalctl -u docker -n 50 --no-pager"
fi
ok "docker.service is active"

# ---------------------------------------------------------------------------
# 6. Verify the installation.
# ---------------------------------------------------------------------------
log "Verifying the installation"
docker --version
docker compose version

if docker info >/dev/null 2>&1; then
  ok "Docker daemon is reachable"
else
  die "Cannot talk to the Docker daemon even as root. Check: sudo journalctl -u docker -n 50 --no-pager"
fi

# hello-world proves the daemon can pull an image and start a container.
# If the registry is blocked this fails without meaning the install is broken,
# so treat it as a warning rather than a fatal error.
if docker run --rm hello-world >/dev/null 2>&1; then
  ok "hello-world test container ran successfully"
else
  warn "Could not run hello-world (registry/network problem?). Docker itself is installed; retry later with: docker run --rm hello-world"
fi

# ---------------------------------------------------------------------------
# 7. Optional: add the login user to the "docker" group.
#
# SECURITY NOTE - read before using this:
#   Membership in the "docker" group is effectively equivalent to root on the
#   host. A docker group member can run, for example:
#       docker run --rm -v /:/host alpine chroot /host sh
#   and get a root shell on the host filesystem. Only add users you would trust
#   with sudo. On a shared or production server, leave users out of the group
#   and run the occasional docker command with sudo instead.
#
#   The group change only applies to NEW login sessions. Log out and back in,
#   or run "newgrp docker" in the current shell. It does not affect this
#   script, which runs as root anyway.
#
# Opt out with: sudo SKIP_DOCKER_GROUP=1 bash scripts/install-docker.sh
# ---------------------------------------------------------------------------
TARGET_USER="${SUDO_USER:-}"
if [[ "${SKIP_DOCKER_GROUP:-0}" == "1" ]]; then
  warn "SKIP_DOCKER_GROUP=1: leaving docker group membership unchanged"
elif [[ -z "${TARGET_USER}" || "${TARGET_USER}" == "root" ]]; then
  warn "Could not determine a non-root login user to add to the docker group."
  warn "If you want that, run: sudo usermod -aG docker <your-username>"
else
  if id -nG "${TARGET_USER}" | tr ' ' '\n' | grep -qx 'docker'; then
    ok "${TARGET_USER} is already in the docker group"
  else
    usermod -aG docker "${TARGET_USER}"
    ok "Added ${TARGET_USER} to the docker group"
    warn "Log out and back in (or run 'newgrp docker') before running docker without sudo."
  fi
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
log "Docker installation complete"

cat <<'EOF'
    Installed:
      docker-ce, docker-ce-cli, containerd.io,
      docker-buildx-plugin, docker-compose-plugin

    Useful checks:
      docker --version
      docker compose version
      docker info
      docker run --rm hello-world

    Reminder: the docker group is root-equivalent. Treat membership as carefully
    as you would treat sudo access.
EOF
