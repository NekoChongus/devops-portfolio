#!/usr/bin/env bash
#
# common.sh - prepare a node to join a kubeadm cluster.
#
# Run this on BOTH nodes (control plane and worker) before anything else.
# It is safe to run twice: every step checks the current state first.
#
# Usage:
#   sudo bash scripts/common.sh
#   sudo env KVER=v1.36 bash scripts/common.sh
#
# What it does:
#   1. disables swap (kubelet refuses to run with swap on by default)
#   2. loads the overlay and br_netfilter kernel modules
#   3. sets the sysctls Kubernetes networking needs
#   4. installs containerd and switches it to the systemd cgroup driver
#   5. installs kubelet, kubeadm and kubectl from pkgs.k8s.io
#   6. holds those three packages so an apt upgrade cannot break the cluster
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

# Kubernetes minor version to install, from the pkgs.k8s.io "stable" channel.
# v1.36 means the repo https://pkgs.k8s.io/core:/stable:/v1.36/deb/
# Override with: sudo KVER=v1.36 bash scripts/common.sh
KVER="${KVER:-v1.36}"

# Ubuntu release codename used for the Docker (containerd) apt repo.
# Read from /etc/os-release instead of hardcoding it, so 22.04 and 24.04
# both work.
OS_CODENAME="$(. /etc/os-release && echo "${VERSION_CODENAME:-}")"

export DEBIAN_FRONTEND=noninteractive

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

log()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '\033[1;32m[ok]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*"; }
die()  { printf '\n\033[1;31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }

# apt-get with a lock timeout: on a fresh EC2 instance the unattended-upgrades
# service often holds the dpkg lock for the first minute or two.
apt_get() {
  apt-get -o DPkg::Lock::Timeout=120 "$@"
}

# ---------------------------------------------------------------------------
# Sanity checks
# ---------------------------------------------------------------------------

if [[ ${EUID} -ne 0 ]]; then
  die "This script must run as root. Use: sudo bash scripts/common.sh"
fi

if [[ -z "${OS_CODENAME}" ]]; then
  die "Could not read VERSION_CODENAME from /etc/os-release. Is this Ubuntu?"
fi

if ! command -v apt-get >/dev/null 2>&1; then
  die "apt-get not found. These instructions are for Ubuntu/Debian only."
fi

if [[ ! "${KVER}" =~ ^v1\.[0-9]+$ ]]; then
  die "KVER must look like v1.36 (got '${KVER}')."
fi

log "Preparing $(hostname) for Kubernetes ${KVER}"

# ---------------------------------------------------------------------------
# 1. Disable swap
#
# kubelet fails its preflight check when swap is active, because the scheduler
# cannot make reliable memory assumptions. Disable it now and comment it out of
# /etc/fstab so it does not come back after a reboot.
# ---------------------------------------------------------------------------

log "Disabling swap"

if [[ -n "$(swapon --show=NAME --noheadings 2>/dev/null)" ]]; then
  swapoff -a
  ok "swapoff -a done"
else
  info "swap is already off"
fi

# Comment out any active swap line in fstab. The -E regex only matches lines
# that do NOT already start with '#', so running this twice is harmless.
if grep -Eq '^[[:space:]]*[^#[:space:]].*[[:space:]]swap[[:space:]]' /etc/fstab; then
  cp -a /etc/fstab /etc/fstab.bak."$(date +%Y%m%d%H%M%S)"
  sed -i -E 's|^([[:space:]]*[^#[:space:]].*[[:space:]]swap[[:space:]].*)$|#\1|' /etc/fstab
  ok "commented swap entry out of /etc/fstab"
else
  info "no active swap entry in /etc/fstab"
fi

# ---------------------------------------------------------------------------
# 2. Kernel modules
#
# overlay:     the filesystem driver containerd uses for image layers.
# br_netfilter: lets iptables see traffic that is bridged between pods.
# Written to /etc/modules-load.d so they load at boot.
# ---------------------------------------------------------------------------

log "Loading kernel modules (overlay, br_netfilter)"

cat > /etc/modules-load.d/kubernetes.conf <<'EOF'
# Loaded at boot for containerd + Kubernetes pod networking.
overlay
br_netfilter
EOF

modprobe overlay
modprobe br_netfilter

for module in overlay br_netfilter; do
  if lsmod | grep -q "^${module}[[:space:]]"; then
    ok "${module} loaded"
  else
    die "${module} did not load. Check 'dmesg' and your kernel."
  fi
done

# ---------------------------------------------------------------------------
# 3. Sysctls
#
# bridge-nf-call-iptables: makes bridged pod traffic pass through iptables so
#   NetworkPolicy and Service rules work.
# ip_forward: required for any packet to be routed between pod subnets and
#   between nodes. kubeadm join refuses to run when this is 0.
# ---------------------------------------------------------------------------

log "Applying Kubernetes sysctls"

cat > /etc/sysctl.d/99-kubernetes-cri.conf <<'EOF'
# Required by Kubernetes networking (kubeadm preflight checks these).
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF

sysctl --system >/dev/null

for key in net.bridge.bridge-nf-call-iptables net.bridge.bridge-nf-call-ip6tables net.ipv4.ip_forward; do
  value="$(sysctl -n "${key}")"
  if [[ "${value}" == "1" ]]; then
    ok "${key} = 1"
  else
    die "${key} = ${value}, expected 1. Did br_netfilter load?"
  fi
done

# ---------------------------------------------------------------------------
# 4. containerd
#
# Installed from Docker's apt repository (package: containerd.io), which is the
# path the Kubernetes documentation recommends. The important change after
# install is SystemdCgroup = true: kubelet and containerd must agree on the
# cgroup driver, and systemd is what Ubuntu boots with.
# ---------------------------------------------------------------------------

log "Installing containerd"

apt_get update -y
apt_get install -y ca-certificates curl gnupg apt-transport-https

install -m 0755 -d /etc/apt/keyrings

if [[ ! -s /etc/apt/keyrings/docker.asc ]]; then
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
    -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  ok "added Docker apt signing key"
else
  info "Docker apt signing key already present"
fi

echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${OS_CODENAME} stable" \
  > /etc/apt/sources.list.d/docker.list

apt_get update -y
apt_get install -y containerd.io

# Generate the default config only when needed, then flip the cgroup driver.
# Regenerating an existing config would silently drop local customisations.
mkdir -p /etc/containerd

if [[ -f /etc/containerd/config.toml ]] && grep -q 'SystemdCgroup = true' /etc/containerd/config.toml; then
  info "containerd config already uses SystemdCgroup = true"
else
  containerd config default > /etc/containerd/config.toml
  # The default template ships with 'SystemdCgroup = false' under the runc
  # runtime options. There is exactly one occurrence in the generated file.
  sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml

  if ! grep -q 'SystemdCgroup = true' /etc/containerd/config.toml; then
    die "Could not set SystemdCgroup = true in /etc/containerd/config.toml"
  fi
  ok "containerd configured with SystemdCgroup = true"
fi

systemctl enable --now containerd
systemctl restart containerd

if systemctl is-active --quiet containerd; then
  ok "containerd is $(containerd --version)"
else
  die "containerd failed to start. Check: journalctl -u containerd -n 50 --no-pager"
fi

# ---------------------------------------------------------------------------
# 5. kubelet, kubeadm, kubectl
#
# pkgs.k8s.io is the community-owned package repository. Using it (instead of
# the old apt.kubernetes.io) means the kubelet, kubeadm and kubectl we install
# all belong to the same minor version, which avoids the version-skew problems
# described in TROUBLESHOOTING.md.
# ---------------------------------------------------------------------------

log "Installing kubelet, kubeadm and kubectl (${KVER})"

curl -fsSL "https://pkgs.k8s.io/core:/stable:/${KVER}/deb/Release.key" \
  | gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
chmod a+r /etc/apt/keyrings/kubernetes-apt-keyring.gpg

echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${KVER}/deb/ /" \
  > /etc/apt/sources.list.d/kubernetes.list

apt_get update -y
apt_get install -y kubelet kubeadm kubectl

# Hold the three packages. An unattended 'apt upgrade' can otherwise move
# kubelet ahead of the control plane's kubeadm and the node stops joining.
apt-mark hold kubelet kubeadm kubectl >/dev/null
ok "packages held: $(apt-mark showhold | tr '\n' ' ')"

# kubelet is intentionally NOT started here. Before 'kubeadm init' or
# 'kubeadm join' it has no kubelet.conf and would crash-loop. kubeadm starts
# and enables it at the right moment.

# ---------------------------------------------------------------------------
# 6. Summary
# ---------------------------------------------------------------------------

log "Done with common preparation on $(hostname)"

printf '    %-28s %s\n' "kubeadm:"    "$(kubeadm version -o short)"
printf '    %-28s %s\n' "kubectl:"    "$(kubectl version --client -o json 2>/dev/null | sed -n 's/.*"gitVersion": *"\([^"]*\)".*/\1/p' | head -n1)"
printf '    %-28s %s\n' "kubelet:"    "$(kubelet --version | awk '{print $2}')"
printf '    %-28s %s\n' "containerd:" "$(containerd --version | awk '{print $3}')"
printf '    %-28s %s\n' "swap:"       "$([[ -z "$(swapon --show=NAME --noheadings)" ]] && echo off || echo ON)"
printf '    %-28s %s\n' "ip_forward:" "$(sysctl -n net.ipv4.ip_forward)"

echo
info "Next step:"
info "  control plane -> sudo bash scripts/master.sh"
info "  worker        -> sudo bash scripts/worker.sh 'kubeadm join ...'"
