# Project 02: Two-Node Kubernetes Cluster on AWS EC2 (kubeadm + Flannel)

**DevOps portfolio — Stage 2 of 5.** A hands-on lab where I built a small
Kubernetes cluster from scratch instead of using EKS. Two Ubuntu EC2 instances
in `ap-south-1` (Mumbai): one control plane, one worker. Everything is
bootstrapped by hand with `kubeadm`, containerd as the container runtime, and
Flannel for pod networking.

The goal was to understand what a managed control plane hides: certificates,
static pods, the CNI handshake, kubelet bootstrap, and why a node sits in
`NotReady`.

> **This is a learning lab, not a production cluster.** No high availability, no
> ingress, no TLS for workloads, no backups, no monitoring. See
> [Limitations](#limitations).

---

## Contents

- [Cluster at a glance](#cluster-at-a-glance)
- [Architecture](#architecture)
- [Tech stack](#tech-stack)
- [Repository layout](#repository-layout)
- [Prerequisites](#prerequisites)
- [Security group](#security-group)
- [Setup](#setup)
- [Verifying the cluster](#verifying-the-cluster)
- [Cleanup](#cleanup)
- [Cost warning](#cost-warning)
- [Limitations](#limitations)
- [What I learned](#what-i-learned)
- [Troubleshooting](#troubleshooting)
- [References](#references)

---

## Cluster at a glance

| Item | Value |
| --- | --- |
| AWS region | `ap-south-1` (Mumbai) |
| Instances | 2 × `c7i-flex.large` (2 vCPU, 4 GiB RAM) |
| Roles | 1 control plane (`master`), 1 worker (`worker`) |
| OS | Ubuntu (apt-based), 22.04/24.04 LTS |
| VPC | Default VPC, `172.31.0.0/16` |
| Container runtime | containerd, `SystemdCgroup = true` |
| Kubernetes | `v1.36`, packages from `pkgs.k8s.io` |
| Bootstrap tool | `kubeadm` (`kubeadm init` / `kubeadm join`) |
| CNI | Flannel, VXLAN |
| Pod CIDR | `10.244.0.0/16` |
| Test workload | nginx Deployment (2 replicas) + NodePort Service |
| Control plane scheduling | Tainted, so workloads land on the worker |

---

## Architecture

```mermaid
flowchart LR
    subgraph LAPTOP["My laptop"]
        SSH["ssh<br/>(kubectl runs on the master)"]
    end

    subgraph AWS["AWS ap-south-1 · VPC 172.31.0.0/16 · one shared security group"]
        subgraph CP["Control plane · c7i-flex.large · Ubuntu"]
            API["kube-apiserver<br/>:6443"]
            ETCD[("etcd<br/>:2379")]
            SCH["kube-scheduler"]
            CM["kube-controller-manager"]
            KUBELET1["kubelet + containerd"]
        end

        subgraph WK["Worker · c7i-flex.large · Ubuntu"]
            KUBELET2["kubelet + containerd"]
            PROXY["kube-proxy"]
            FL["flanneld<br/>(DaemonSet)"]
            POD1["nginx pod<br/>10.244.1.x"]
            POD2["nginx pod<br/>10.244.1.y"]
        end
    end

    SSH -->|"SSH 22"| CP
    SSH -->|"NodePort 30080"| WK
    API <-->|"read/write"| ETCD
    SCH --> API
    CM --> API
    KUBELET1 -->|"watch / report"| API
    KUBELET2 -->|"watch / report"| API
    KUBELET2 --- PROXY
    KUBELET2 --- POD1
    KUBELET2 --- POD2
    KUBELET1 <-.->|"VXLAN UDP 8472<br/>pod traffic"| FL
    FL --- POD1
    FL --- POD2
```

How a request actually flows when I run `curl http://<worker-public-ip>:30080`:

1. The packet hits the worker's ENI on port 30080. The security group allows it
   from my IP only.
2. `kube-proxy` has programmed iptables rules for the NodePort Service, which
   DNAT the packet to one of the two pod IPs on `10.244.1.0/24`.
3. The pod answers; the reply is SNATed back so my laptop sees a normal HTTP
   response.

Pod-to-pod traffic across nodes takes a different path: the pod sends to
`10.244.0.x` or `10.244.1.x`, Flannel's route table sends the frame to the
`flannel.1` VXLAN device, and it is encapsulated in UDP 8472 towards the other
node's private IP. More detail in [docs/architecture.md](docs/architecture.md).

---

## Tech stack

| Layer | Choice | Why |
| --- | --- | --- |
| Compute | EC2 `c7i-flex.large` | Current-gen Intel with 4 GiB, cheaper than `c7i` for the same shape |
| OS | Ubuntu LTS | Familiar, and `kubeadm` docs target it |
| Runtime | containerd | Kubernetes removed dockershim; containerd is the direct CRI path |
| Cgroup driver | systemd | Must match kubelet's default on modern Ubuntu |
| Orchestration | kubeadm v1.36 | Teaches the real bootstrap sequence |
| Networking | Flannel (VXLAN) | Simplest CNI to reason about, one DaemonSet and one binary |
| Workload | nginx + NodePort | Smallest end-to-end proof that scheduling and Service routing work |

---

## Repository layout

```
.
├── README.md                 # this file
├── TROUBLESHOOTING.md        # every failure I actually hit, with fixes
├── .gitignore                # keeps keys, kubeconfigs and tokens out of git
├── .gitattributes            # forces LF line endings on the shell scripts
├── docs/
│   └── architecture.md       # control plane / worker / Flannel internals
├── manifests/
│   └── nginx.yaml            # Deployment (2 replicas) + NodePort Service
└── scripts/
    ├── common.sh             # run on BOTH nodes
    ├── master.sh             # control plane only
    └── worker.sh             # worker only, takes the join command
```

---

## Prerequisites

### AWS side

- An AWS account and permission to create EC2 instances, key pairs and security
  groups.
- Default VPC in `ap-south-1` (any VPC works as long as both nodes share it).
- An EC2 key pair, with the `.pem` file saved locally and `chmod 400` applied.
- A budget alarm. This is the single most useful thing I set up.

### Instances

- 2 × `c7i-flex.large`: 2 vCPU / 4 GiB. The control plane needs ~2 GiB just for
  etcd, the API server, scheduler and controller-manager, so 2 GiB instances
  are too tight.
- Ubuntu 22.04 or 24.04 LTS, x86_64.
- 20 GiB `gp3` root volume each (default 8 GiB fills up with images).
- Both instances in the **same security group**, ideally the same subnet.
- Public IPs are optional but make life easier; the worker needs one only if I
  want to `curl` the NodePort from my laptop.

### Local machine

- An SSH client and `scp`.
- No `kubectl` needed locally: I run it on the control plane over SSH.
- Basic comfort with `systemctl`, `journalctl` and apt.

---

## Security group

One security group attached to **both** instances. The rule that matters most is
the second one: node-to-node traffic is allowed from the VPC range, not from
`0.0.0.0/0`.

| Purpose | Protocol | Port range | Source | Notes |
| --- | --- | --- | --- | --- |
| SSH | TCP | 22 | `<MY_IP>/32` | My laptop only. Never `0.0.0.0/0`. |
| API server | TCP | 6443 | `172.31.0.0/16` | `kubeadm join` and remote `kubectl` |
| kubelet API | TCP | 10250 | `172.31.0.0/16` | `kubectl logs` / `exec` / metrics |
| Flannel VXLAN | UDP | 8472 | `172.31.0.0/16` | Pod-to-pod traffic between nodes |
| NodePort services | TCP | 30000–32767 | `<MY_IP>/32` | Test access to nginx |
| All traffic (VPC) | All | All | `172.31.0.0/16` | Optional catch-all for etcd 2379/2380 and DNS |

Two things I got wrong at first and had to fix:

- A rule whose **source is another security group** only allows traffic from
  instances that have that group attached *and* only on the ENIs in the same
  VPC. Pointing at the wrong group silently blocks 6443, which `kubeadm join`
  reports as a timeout. Use this security group itself (`sg-...`) or the VPC
  CIDR.
- Etcd also talks on 2379/2380. With a single control plane it is localhost
  traffic, so it is not strictly required, but the VPC catch-all rule removes a
  class of surprises if a second control plane is ever added.

---

## Setup

All commands below are run over SSH as the `ubuntu` user. The scripts check for
root and exit with a clear message if they are not started with `sudo`, because
they write to `/etc` and install packages.

### 0. Launch the instances

Console checklist, once per instance:

- **AMI:** Ubuntu Server 22.04 or 24.04 LTS, x86_64
- **Instance type:** `c7i-flex.large`
- **Key pair:** `<KEY>.pem` (download it once, store it outside the repo)
- **Network:** default VPC in `ap-south-1`, both nodes in the same subnet
- **Storage:** 20 GiB `gp3` (the 8 GiB default fills up with images)
- **Security group:** the single shared group described above
- **Public IP:** auto-assign, so I can SSH without a bastion
- **Tags:** `Name=master` and `Name=worker`, to keep them straight

Nothing goes in user data except optional convenience packages. Anything that
must be exact lives in `scripts/`, where I can read the output (see
[TROUBLESHOOTING.md](TROUBLESHOOTING.md#1-ec2-user-data-did-not-run-so-nothing-was-installed)).

Then connect:

```bash
# From my laptop
chmod 400 ~/.ssh/<KEY>.pem
ssh -i ~/.ssh/<KEY>.pem ubuntu@<MASTER_PUBLIC_IP>
ssh -i ~/.ssh/<KEY>.pem ubuntu@<WORKER_PUBLIC_IP>
```

Get the files on your laptop, then copy `scripts` and `manifests` to both nodes
(run from my laptop, once per node):

```bash
# On the laptop: clone the portfolio and enter this project
git clone https://github.com/NekoChongus/devops-portfolio.git
cd devops-portfolio/02-k8s-2node-ec2-lab

# Copy the two folders to the node (once for the control plane, once for the worker)
scp -i ~/.ssh/<KEY>.pem -r scripts manifests ubuntu@<NODE_PUBLIC_IP>:~/
```

Start a `tmux` session on each node before touching apt. If SSH drops during a
package install, dpkg is left half-configured and the next apt command fails.
Recovery is covered in [TROUBLESHOOTING.md](TROUBLESHOOTING.md).

```bash
tmux new -s k8s
```

### 1. Common preparation — both nodes

Run this on the **control plane and the worker**, in either order. It is
idempotent, so re-running it after a mistake is safe.

```bash
sudo bash scripts/common.sh
```

What it does, and why each line exists:

1. **Disables swap** and comments the swap entry out of `/etc/fstab`. kubelet's
   preflight refuses to run with swap enabled.
2. **Loads `overlay` and `br_netfilter`** and persists them in
   `/etc/modules-load.d/kubernetes.conf`. `overlay` is containerd's filesystem
   driver; `br_netfilter` is what lets iptables see bridged pod traffic.
3. **Sets three sysctls** in `/etc/sysctl.d/99-kubernetes-cri.conf`:
   `net.bridge.bridge-nf-call-iptables=1`,
   `net.bridge.bridge-nf-call-ip6tables=1`, `net.ipv4.ip_forward=1`.
4. **Installs containerd** from Docker's apt repo and flips
   `SystemdCgroup = true` in `/etc/containerd/config.toml`. kubelet and
   containerd must agree on the cgroup driver; systemd is the Ubuntu default.
5. **Installs `kubelet`, `kubeadm`, `kubectl`** from
   `https://pkgs.k8s.io/core:/stable:/v1.36/deb/`, then **holds** all three with
   `apt-mark hold` so an unattended upgrade cannot create version skew.

The version is a variable at the top of the script:

```bash
KVER="${KVER:-v1.36}"     # override with: sudo env KVER=v1.36 bash scripts/common.sh
```

Expected tail of the output:

```
==> Done with common preparation on ip-172-31-x-x
    kubeadm:                     v1.36.x
    kubectl:                     v1.36.x
    kubelet:                     v1.36.x
    containerd:                  1.7.x
    swap:                        off
    ip_forward:                  1
```

### 2. Control plane

```bash
sudo bash scripts/master.sh
```

The script:

- refuses to run if `/etc/kubernetes/admin.conf` already exists, and prints the
  `kubeadm reset -f` recovery path instead of failing halfway;
- runs `kubeadm init --pod-network-cidr=10.244.0.0/16`, which generates the CA,
  every component certificate, and the static pod manifests in
  `/etc/kubernetes/manifests`;
- copies `admin.conf` to `~/.kube/config` for the `ubuntu` user with mode `0600`;
- waits for `/readyz`, then applies the official Flannel manifest;
- prints a join command via `kubeadm token create --print-join-command`.

The join command looks like this — the real values are secrets, so they are
placeholders here:

```text
kubeadm join <MASTER_PRIVATE_IP>:6443 --token <TOKEN> \
  --discovery-token-ca-cert-hash sha256:<HASH>
```

The bootstrap token expires after 24 hours. To mint a fresh one later:

```bash
kubeadm token create --print-join-command
```

### 3. Worker

Pass the **entire** join command as one quoted argument:

```bash
sudo bash scripts/worker.sh 'kubeadm join <MASTER_PRIVATE_IP>:6443 --token <TOKEN> --discovery-token-ca-cert-hash sha256:<HASH>'
```

Before joining, the script verifies swap is off, `ip_forward` is `1`,
`br_netfilter` is loaded, containerd is active, `kubeadm`/`kubelet` exist, and
`/etc/kubernetes/kubelet.conf` does not already exist from a partial attempt. It
then does a raw TCP probe of `<MASTER_PRIVATE_IP>:6443`, so a security group
mistake fails in five seconds instead of a long kubeadm timeout.

### 4. Test workload

From the control plane:

```bash
kubectl apply -f manifests/nginx.yaml
kubectl rollout status deployment/nginx
```

Both replicas schedule on the worker because the control plane keeps
`node-role.kubernetes.io/control-plane:NoSchedule`. That taint is the reason I
did not need a `nodeSelector`, and seeing both pods on one node is the proof it
is doing its job.

---

## Verifying the cluster

```bash
# 1. Both nodes present, both Ready, correct versions
kubectl get nodes -o wide

# Expected:
# NAME        STATUS   ROLES           AGE   VERSION   INTERNAL-IP
# ip-172-...  Ready    control-plane   12m   v1.36.x   172.31.x.x
# ip-172-...  Ready    <none>          8m    v1.36.x   172.31.x.y

# 2. Everything in kube-system is Running, and Flannel is up in its own namespace
kubectl get pods -n kube-system -o wide
kubectl -n kube-flannel get pods -o wide

# 3. The two nginx replicas are on the worker with pod IPs in 10.244.x.x
kubectl get pods -o wide -l app=nginx
kubectl get deployment nginx
kubectl get svc nginx

# 4. NodePort answers from outside the cluster (run from my laptop; the
#    security group only allows my IP)
curl -sS http://<WORKER_PUBLIC_IP>:30080 | head -n 5

# 5. Cross-node pod networking: from the control plane, reach a pod IP on the
#    worker directly. This goes over the Flannel VXLAN tunnel, not NodePort.
kubectl get pods -o wide -l app=nginx
curl -sS -m 5 http://<WORKER_POD_IP>:80 | head -n 5
```

If `kubectl get nodes` shows `NotReady`, that is normal until the Flannel pod
on that node has started. If it stays `NotReady`, see
[TROUBLESHOOTING.md](TROUBLESHOOTING.md).

A note on `kubectl` placement: there is no kubeconfig on the worker. Running
`kubectl` there fails with `localhost:8080 connection refused`. That is expected
— either run `kubectl` on the control plane, or copy a kubeconfig deliberately.
I chose the first option because it keeps the credential on one host.

---

## Cleanup

Order matters: drain the worker, reset it, then reset the control plane, then
terminate the instances. Resetting the control plane first leaves the worker
retrying against a dead API server.

```bash
# --- Control plane ---
kubectl delete -f manifests/nginx.yaml
kubectl drain <WORKER_NODE_NAME> --ignore-daemonsets --delete-emptydir-data
kubectl delete node <WORKER_NODE_NAME>

# --- Worker ---
sudo kubeadm reset -f
sudo rm -rf /etc/cni/net.d /var/lib/cni /etc/kubernetes
sudo ip link delete cni0 2>/dev/null || true
sudo ip link delete flannel.1 2>/dev/null || true
rm -rf ~/.kube

# --- Control plane ---
sudo kubeadm reset -f
sudo rm -rf /etc/cni/net.d /var/lib/cni /var/lib/etcd /etc/kubernetes
sudo ip link delete cni0 2>/dev/null || true
sudo ip link delete flannel.1 2>/dev/null || true
rm -rf ~/.kube

# --- AWS ---
# Terminate both instances, then delete the security group and key pair.
# Terminating the instances also deletes their EBS volumes if "Delete on
# termination" is enabled (it is by default for the root volume).
```

If I only want to pause, stopping the instances keeps the EBS volumes and the
configuration but stops the compute charges. I still pay for the volumes and any
public IPv4 addresses. Terminating is the only way to be sure nothing is
billing.

---

## Cost warning

Two `c7i-flex.large` instances plus two 20 GiB `gp3` volumes and two public IPv4
addresses cost money for every hour they exist, whether or not anything is
running in them. On-demand in `ap-south-1`, each instance is on the order of
US$0.10 per hour; check the current [EC2 pricing page for
ap-south-1](https://aws.amazon.com/ec2/pricing/on-demand/) rather than trusting
a number in a README.

Practical habits I picked up:

- Set an AWS Budget with an email alert before launching anything.
- Terminate, do not stop, when the lab is done for the week.
- NodePort exposure is limited to my IP, which also keeps surprise traffic (and
  data transfer charges) down.
- `c7i-flex.large` is cheaper than `c7i.large`, but if the cluster is just for
  learning, `t3.medium` would also work and is often cheaper on spot.

---

## Limitations

Being explicit about what this cluster is **not**:

- **No high availability.** One control plane means one etcd member. If that
  instance stops, the API server is gone and nothing can be scheduled or
  changed. There is no quorum to survive anything.
- **No load balancer in front of the API server**, so no stable endpoint across
  control plane restarts.
- **No ingress controller and no TLS for the test workload.** nginx is served
  over plain HTTP on a NodePort. There is no cert-manager and no DNS.
- **No persistent storage.** No CSI driver and no StorageClass are installed, so
  a PersistentVolumeClaim has nowhere to bind. Anything a pod writes disappears
  with the pod.
- **No backups.** etcd is not snapshotted. A `kubeadm reset` destroys the
  cluster state.
- **No monitoring, logging or alerting.** I read `kubectl get pods` and
  `journalctl` by hand.
- **No network policies.** Flannel alone does not enforce them; pods can talk to
  each other freely.
- **Not hardened.** No CIS benchmark run, no audit logging, no Pod Security
  Standards, no secrets encryption at rest in etcd.
- **Single AZ.** Both nodes are in one availability zone, so an AZ event takes
  the whole lab down.
- **Not production ready**, and I would not put anything I care about on it.

---

## What I learned

- **kubeadm is a certificate authority and a static-pod generator, not magic.**
  Seeing `/etc/kubernetes/manifests/*.yaml` and the certs under
  `/etc/kubernetes/pki/` made the control plane feel like ordinary processes on
  ordinary hardware.
- **A CNI is not optional.** Nodes stay `NotReady` until Flannel gives them a
  pod network. That is the intended state, not a broken install.
- **The error message tells you which layer failed.** `Connection refused` means
  something answered and rejected (or nothing is listening on that port);
  `timed out` usually means a firewall dropped the packet silently. That one
  distinction saved me an hour on 6443.
- **Version skew is easy to create and hard to see.** Installing kubelet from a
  `v1.29` repo on a `v1.36` cluster produced cryptic join errors. Pinning the
  repo with `KVER` and holding packages fixed it for good.
- **`kubectl` is just a client with a kubeconfig.** Running it on the worker
  without credentials falls back to `localhost:8080`, which has nothing to do
  with the cluster being broken.
- **EC2 user data is a first-boot-only mechanism.** Editing it later does
  nothing to a running instance. My first attempt at "just change the user data"
  silently did nothing, which is why everything is scripted and idempotent now.
- **Idempotence pays for itself.** `kubeadm reset` and re-running `common.sh`
  became my normal loop. Scripts that check state before acting made that loop
  take minutes instead of a rebuild.
- **A single control plane is a single point of failure**, in a way that is
  obvious on a diagram and much more obvious when etcd will not come back.

---

## Troubleshooting

Every issue I hit — user data not running, 6443 timeouts, version skew, broken
dpkg, `ip_forward` preflight failures, the wrong security group source, and
`NotReady` nodes — is written up with symptom, cause and fix in
[TROUBLESHOOTING.md](TROUBLESHOOTING.md).

---

## References

- [Installing kubeadm](https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/install-kubeadm/)
- [Creating a cluster with kubeadm](https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/create-cluster-kubeadm/)
- [Container runtimes: containerd and the systemd cgroup driver](https://kubernetes.io/docs/setup/production-environment/container-runtimes/)
- [Flannel on Kubernetes](https://github.com/flannel-io/flannel)
- [pkgs.k8s.io package repositories](https://pkgs.k8s.io/)
