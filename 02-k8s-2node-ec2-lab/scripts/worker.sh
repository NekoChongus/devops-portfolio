#!/usr/bin/env bash
#
# worker.sh - join a worker node to an existing control plane.
#
# Run this ONLY on the worker node, after scripts/common.sh has completed on it
# and the control plane has Flannel installed.
#
# Usage:
#   sudo bash scripts/worker.sh 'kubeadm join <MASTER_PRIVATE_IP>:6443 --token <TOKEN> \
#     --discovery-token-ca-cert-hash sha256:<HASH>'
#
# The whole join command must be passed as a single quoted argument.
#
# Why validate before joining: kubeadm's own preflight runs late, and a failed
# join leaves half-written files in /etc/kubernetes that make the next attempt
# noisier. Checking the four things kubeadm will check anyway costs seconds.
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

log()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '\033[1;32m[ok]\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31m[fail]\033[0m %s\n' "$*" >&2; }
die()  { printf '\n\033[1;31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------

JOIN_CMD="${1:-}"

if [[ ${EUID} -ne 0 ]]; then
  die "This script must run as root. Use: sudo bash scripts/worker.sh 'kubeadm join ...'"
fi

if [[ -z "${JOIN_CMD}" ]]; then
  cat >&2 <<'EOF'
Usage: sudo bash scripts/worker.sh 'kubeadm join <MASTER_PRIVATE_IP>:6443 --token <TOKEN> --discovery-token-ca-cert-hash sha256:<HASH>'

Get the command from the control plane with:
  kubeadm token create --print-join-command
EOF
  exit 1
fi

# Only ever execute something that is actually a kubeadm join. This stops a
# copy-paste accident (or a stray shell metacharacter) from doing something
# unexpected as root.
if [[ "${JOIN_CMD}" != kubeadm\ join* ]]; then
  die "The argument must start with 'kubeadm join'. Got: ${JOIN_CMD:0:40}..."
fi

# ---------------------------------------------------------------------------
# 1. Check that common.sh actually ran
#
# These are exactly the conditions kubeadm's preflight checks, but failing here
# gives a clearer message than a preflight stack trace after a long timeout.
# ---------------------------------------------------------------------------

log "Checking node prerequisites"

problems=0

# Swap must be off. kubelet refuses to start with it on.
if [[ -n "$(swapon --show=NAME --noheadings 2>/dev/null)" ]]; then
  fail "Swap is still enabled. Fix: sudo swapoff -a, then comment the swap line in /etc/fstab."
  problems=$((problems + 1))
else
  ok "swap is off"
fi

# ip_forward must be 1 or the pod network cannot route between nodes.
ip_forward="$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo 0)"
if [[ "${ip_forward}" != "1" ]]; then
  fail "net.ipv4.ip_forward = ${ip_forward}, expected 1. Re-run scripts/common.sh (or: sudo sysctl -w net.ipv4.ip_forward=1)."
  problems=$((problems + 1))
else
  ok "net.ipv4.ip_forward = 1"
fi

# br_netfilter must be loaded for the bridge sysctls to exist.
if lsmod | grep -q '^br_netfilter[[:space:]]'; then
  ok "br_netfilter is loaded"
else
  fail "br_netfilter is not loaded. Fix: sudo modprobe br_netfilter (common.sh writes it to /etc/modules-load.d)."
  problems=$((problems + 1))
fi

# containerd must be running: kubeadm talks to it over the CRI socket.
if systemctl is-active --quiet containerd; then
  ok "containerd is running"
else
  fail "containerd is not running. Fix: sudo systemctl start containerd, then check journalctl -u containerd."
  problems=$((problems + 1))
fi

# kubeadm and kubelet must be installed at all.
for binary in kubeadm kubelet; do
  if command -v "${binary}" >/dev/null 2>&1; then
    ok "${binary} found at $(command -v "${binary}")"
  else
    fail "${binary} is missing. Run scripts/common.sh first."
    problems=$((problems + 1))
  fi
done

# A previous failed attempt leaves the node marked as joined. kubeadm join will
# refuse to continue until that state is cleared.
if [[ -f /etc/kubernetes/kubelet.conf ]]; then
  fail "This node already has /etc/kubernetes/kubelet.conf (a previous join partly succeeded)."
  info "Clear it with: sudo kubeadm reset -f && sudo rm -rf /etc/cni/net.d \$HOME/.kube"
  problems=$((problems + 1))
fi

if [[ "${problems}" -gt 0 ]]; then
  die "${problems} prerequisite check(s) failed. Fix them and run this script again."
fi

# ---------------------------------------------------------------------------
# 2. Confirm the API server is reachable before committing to the join
#
# A security group that blocks 6443 shows up as a long kubeadm timeout. A quick
# TCP probe turns that into a one-line error. nc is not always installed, so
# fall back to bash's /dev/tcp.
# ---------------------------------------------------------------------------

MASTER_ADDR="$(awk '{print $3}' <<< "${JOIN_CMD}")"
MASTER_HOST="${MASTER_ADDR%%:*}"
MASTER_PORT="${MASTER_ADDR##*:}"
MASTER_PORT="${MASTER_PORT:-6443}"

log "Checking TCP connectivity to ${MASTER_HOST}:${MASTER_PORT}"

if command -v nc >/dev/null 2>&1; then
  reachable() { nc -z -w 5 "${MASTER_HOST}" "${MASTER_PORT}" >/dev/null 2>&1; }
else
  reachable() { timeout 5 bash -c ">/dev/tcp/${MASTER_HOST}/${MASTER_PORT}" >/dev/null 2>&1; }
fi

if ! reachable; then
  fail "Cannot reach ${MASTER_HOST}:${MASTER_PORT}."
  info "Most likely causes:"
  info "  - the security group rule for 6443 allows the wrong source (should be this"
  info "    security group itself or the VPC CIDR, e.g. 172.31.0.0/16), not another group"
  info "  - the two instances are in different subnets/VPCs with no peering"
  info "  - the control plane is stopped, or kubelet is not running there"
  info "Verify from here with: curl -k https://${MASTER_HOST}:${MASTER_PORT}/healthz"
  die "Aborting before kubeadm join."
fi

ok "API server is reachable"

# ---------------------------------------------------------------------------
# 3. Join
# ---------------------------------------------------------------------------

log "Running kubeadm join"
info "This pulls the pause image and writes the kubelet config, then starts kubelet."

# The command comes from the control plane and was validated above. Quoting it
# as a single string is why 'eval' is used instead of splitting on spaces.
eval "${JOIN_CMD}"

ok "kubeadm join completed"

# ---------------------------------------------------------------------------
# 4. What to check next
# ---------------------------------------------------------------------------

log "Next steps"

cat <<EOF
    Back on the control plane, confirm the node registered:

      kubectl get nodes -o wide

    The worker will show NotReady until its flannel pod starts (usually under
    a minute). If it stays NotReady, check:

      kubectl -n kube-flannel get pods -o wide
      sudo journalctl -u kubelet -n 100 --no-pager

    Then schedule the test workload from the control plane:

      kubectl apply -f manifests/nginx.yaml
EOF
