#!/usr/bin/env bash
#
# master.sh - initialise the control plane and install the CNI.
#
# Run this ONLY on the control plane node, after scripts/common.sh has
# completed successfully on it.
#
# Usage:
#   sudo bash scripts/master.sh
#
# The CNI must exist before any node can reach Ready. Flannel is applied here,
# immediately after kubeadm init, so the control plane stops showing NotReady
# as soon as its own flannel pod comes up.
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

# Must match Flannel's default network in kube-flannel.yml (net-conf.json).
# Changing one without the other breaks pod-to-pod routing across nodes.
POD_CIDR="10.244.0.0/16"

# This is the official manifest Kubernetes' own docs point at. It tracks the
# latest Flannel release, so pin a versioned URL once you are happy with it:
#   https://github.com/flannel-io/flannel/releases/download/vX.Y.Z/kube-flannel.yml
# Override with: sudo env FLANNEL_MANIFEST=<url> bash scripts/master.sh
FLANNEL_MANIFEST="${FLANNEL_MANIFEST:-https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml}"

# Local Linux user that gets a working ~/.kube/config.
KUBE_USER="${KUBE_USER:-ubuntu}"

export DEBIAN_FRONTEND=noninteractive

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

log()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '\033[1;32m[ok]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*"; }
die()  { printf '\n\033[1;31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Sanity checks
# ---------------------------------------------------------------------------

if [[ ${EUID} -ne 0 ]]; then
  die "This script must run as root. Use: sudo bash scripts/master.sh"
fi

for binary in kubeadm kubelet kubectl; do
  command -v "${binary}" >/dev/null 2>&1 \
    || die "${binary} not found. Run scripts/common.sh first."
done

# A second 'kubeadm init' on an initialised node fails in confusing ways:
# ports 6443/10257/10259 already in use and the static pod manifests already
# exist. Stop early and tell the operator what to do instead.
if [[ -f /etc/kubernetes/admin.conf ]]; then
  warn "This node already looks initialised (/etc/kubernetes/admin.conf exists)."
  info "Check the current state with:"
  info "  sudo kubectl --kubeconfig /etc/kubernetes/admin.conf get nodes"
  info "To rebuild this node from scratch:"
  info "  sudo kubeadm reset -f"
  info "  sudo rm -rf /etc/cni/net.d /var/lib/etcd \$HOME/.kube"
  info "  then run this script again."
  die "Refusing to run kubeadm init on an existing control plane."
fi

if [[ "$(sysctl -n net.ipv4.ip_forward)" != "1" ]]; then
  die "net.ipv4.ip_forward is not 1. Run scripts/common.sh first."
fi

if [[ -n "$(swapon --show=NAME --noheadings 2>/dev/null)" ]]; then
  die "Swap is still enabled. Run scripts/common.sh first."
fi

if ! systemctl is-active --quiet containerd; then
  die "containerd is not running. Run scripts/common.sh first."
fi

# ---------------------------------------------------------------------------
# 1. kubeadm init
#
# kubeadm generates the CA, all component certificates, the static pod
# manifests in /etc/kubernetes/manifests, and the bootstrap token. It also
# enables kubelet with a generated /etc/kubernetes/kubelet.conf.
#
# --pod-network-cidr is what Flannel will hand out to pods. On EC2 the API
# server advertise address is taken from the primary ENI (the private IP), so
# it does not need to be passed explicitly for this single-NIC setup.
# ---------------------------------------------------------------------------

log "Running kubeadm init (pod CIDR ${POD_CIDR})"
info "This takes a couple of minutes while control plane images are pulled."

# Any extra arguments are forwarded, e.g.:
#   sudo bash scripts/master.sh --apiserver-advertise-address=<MASTER_PRIVATE_IP>
kubeadm init --pod-network-cidr="${POD_CIDR}" "$@"

ok "kubeadm init finished"

# ---------------------------------------------------------------------------
# 2. kubeconfig for the ubuntu user
#
# admin.conf is the cluster-admin credential. Copy it to the login user with
# 0600 so plain 'kubectl' works without sudo or --kubeconfig.
# Never commit this file - it is in .gitignore for a reason.
# ---------------------------------------------------------------------------

log "Configuring kubeconfig for '${KUBE_USER}'"

if id "${KUBE_USER}" >/dev/null 2>&1; then
  USER_HOME="$(getent passwd "${KUBE_USER}" | cut -d: -f6)"
  install -d -m 0755 -o "${KUBE_USER}" -g "$(id -gn "${KUBE_USER}")" "${USER_HOME}/.kube"
  install -m 0600 -o "${KUBE_USER}" -g "$(id -gn "${KUBE_USER}")" \
    /etc/kubernetes/admin.conf "${USER_HOME}/.kube/config"
  ok "wrote ${USER_HOME}/.kube/config (mode 0600)"
else
  warn "user '${KUBE_USER}' does not exist; skipping kubeconfig copy."
  info "Use: export KUBECONFIG=/etc/kubernetes/admin.conf"
fi

# Use the admin credential for the rest of this script.
export KUBECONFIG=/etc/kubernetes/admin.conf

# ---------------------------------------------------------------------------
# 3. Wait for the API server
# ---------------------------------------------------------------------------

log "Waiting for the API server to answer /readyz"

for _ in $(seq 1 30); do
  if kubectl get --raw='/readyz' >/dev/null 2>&1; then
    ok "API server is answering"
    break
  fi
  sleep 2
done

kubectl get --raw='/readyz' >/dev/null 2>&1 \
  || die "API server never became ready. Check: journalctl -u kubelet -n 100 --no-pager"

# ---------------------------------------------------------------------------
# 4. Flannel
#
# Flannel runs as a DaemonSet (kube-flannel namespace). It allocates a
# /24 slice of 10.244.0.0/16 per node and encapsulates traffic between nodes
# over VXLAN UDP 8472. Without this, nodes stay NotReady and pods get no IP.
#
# On EC2, Flannel needs to know which interface to advertise. kube-flannel.yml
# takes the interface from the node's InternalIP annotation, which kubelet sets
# to the ENI private IP, so the stock manifest works without edits here.
# ---------------------------------------------------------------------------

log "Applying Flannel CNI"

kubectl apply -f "${FLANNEL_MANIFEST}"
ok "Flannel manifest applied"

log "Waiting for Flannel pods to be created"

for _ in $(seq 1 30); do
  count="$(kubectl -n kube-flannel get pods --no-headers 2>/dev/null | wc -l)"
  if [[ "${count}" -ge 1 ]]; then
    break
  fi
  sleep 2
done

kubectl -n kube-flannel get pods -o wide || true

# ---------------------------------------------------------------------------
# 5. Join command
#
# 'token create --print-join-command' prints a ready-to-paste command including
# --discovery-token-ca-cert-hash. Tokens expire after 24 hours by default.
# Treat the output as a secret: it grants a node the ability to join.
# ---------------------------------------------------------------------------

log "Join command for the worker"

JOIN_CMD="$(kubeadm token create --print-join-command)"

printf '\n    %s\n\n' "${JOIN_CMD}"
info "Run that on the worker as:"
info "  sudo bash scripts/worker.sh '${JOIN_CMD}'"
warn "Do not paste this into a ticket, chat or commit. It expires in 24h."

# ---------------------------------------------------------------------------
# 6. Summary
# ---------------------------------------------------------------------------

log "Control plane summary"

kubectl get nodes -o wide || true
echo
kubectl -n kube-system get pods -o wide || true

echo
info "The control plane node may still show NotReady for a minute or two"
info "while its flannel pod pulls and starts. That is expected."
