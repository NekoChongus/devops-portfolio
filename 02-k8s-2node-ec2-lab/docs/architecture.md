# Architecture

This document explains what is actually running on the two instances, and how a
packet gets from my laptop to a pod and back. It is the mental model I wish I
had before running `kubeadm init` for the first time.

## Shape of the cluster

```text
                        AWS ap-south-1, VPC 172.31.0.0/16
 ┌──────────────────────────────────────────────────────────────────────────┐
 │  Security group: SSH 22 (my IP), 6443/10250 TCP + 8472 UDP (VPC CIDR),   │
 │                  NodePort 30000-32767 (my IP)                            │
 │                                                                          │
 │  ┌────────────────────────────┐        ┌────────────────────────────┐    │
 │  │ control plane              │        │ worker                     │    │
 │  │ c7i-flex.large             │        │ c7i-flex.large             │    │
 │  │                            │        │                            │    │
 │  │  kube-apiserver  :6443     │        │  kubelet           :10250  │    │
 │  │  etcd            :2379     │◄──────►│  containerd                │    │
 │  │  kube-scheduler            │  TCP   │  kube-proxy                │    │
 │  │  controller-manager        │  6443  │  flanneld (DaemonSet)      │    │
 │  │  kubelet + containerd      │        │                            │    │
 │  │  flanneld (DaemonSet)      │        │  nginx pod  10.244.1.5     │    │
 │  │                            │◄──UDP──│  nginx pod  10.244.1.6     │    │
 │  │  pod CIDR 10.244.0.0/24    │   8472 │  pod CIDR 10.244.1.0/24    │    │
 │  └────────────────────────────┘        └────────────────────────────┘    │
 └──────────────────────────────────────────────────────────────────────────┘
              ▲ SSH / NodePort 30080
              │
        my laptop
```

Both instances run the same preparation: swap off, `overlay` and `br_netfilter`
loaded, the Kubernetes sysctls set, containerd with `SystemdCgroup = true`,
and kubelet/kubeadm/kubectl pinned and held at `v1.36`.

The difference between them is only which `kubeadm` command ran:
`kubeadm init` writes the control plane static pods and the certificates;
`kubeadm join` writes a kubelet config and a bootstrap credential.

---

## Control plane components

All four run as **static pods**. kubelet watches `/etc/kubernetes/manifests/` and
starts whatever YAML appears there, before the API server exists. This is the
bootstrap trick that makes a self-hosted control plane possible: the API server
is just a container that kubelet was told to run by a file on disk.

### kube-apiserver

The only component that talks to etcd, and the only one clients talk to.

- Serves the REST API on `:6443` (HTTPS).
- Authenticates every request: client certificates (that is what
  `admin.conf` and the kubelet certs are), bootstrap tokens, ServiceAccount
  tokens.
- Authorizes via RBAC.
- Runs admission controllers (LimitRanger, ServiceAccount, ResourceQuota, the
  Pod Security admission plugin, and so on).
- Watches etcd and streams changes to every watcher: kubelet, scheduler,
  controller-manager, kube-proxy, and my `kubectl` session.

Because every other component is a client of the API server, the cluster's
"health" is mostly the API server's health.

### etcd

A distributed key-value store, and the only stateful part of the cluster. Every
object — Deployments, Pods, Secrets, the Service CIDR, node registrations — is a
key in etcd.

- Only the API server connects to it. Nothing else writes to etcd directly.
- In this lab there is exactly **one** member, so there is no quorum to lose and
  no redundancy at all. If the instance dies, the cluster's state is gone with
  it. In a real HA setup there would be three or five members across AZs.
- Data lives in `/var/lib/etcd` on the control plane's EBS volume.

### kube-scheduler

Watches for Pods with no `nodeName` and picks a node for them. Two phases:

1. **Filtering** removes nodes that cannot run the pod: insufficient CPU or
   memory, taints the pod does not tolerate, volume zone mismatches, node
   affinity rules.
2. **Scoring** ranks the remaining nodes: spreading, image locality, inter-pod
   affinity.

The result is written back to the Pod as `spec.nodeName`. The scheduler does not
start anything — kubelet on the chosen node notices the binding and does the
work.

In this cluster the control plane carries
`node-role.kubernetes.io/control-plane:NoSchedule`, so filtering leaves only the
worker. Both nginx replicas therefore land on the worker, which is exactly what
the taint is designed to do.

### kube-controller-manager

A single binary running many independent control loops. Each loop compares
"desired state" (from the API server) with "observed state" and acts to close
the gap:

| Controller | Job |
| --- | --- |
| Node controller | Marks nodes unreachable/NotReady when heartbeats stop |
| ReplicaSet controller | Creates or deletes Pods to match `replicas` |
| Deployment controller | Manages ReplicaSets during rollouts |
| EndpointSlice controller | Maintains the list of ready pod IPs behind a Service |
| ServiceAccount / token controllers | Issue credentials for pods |
| Namespace controller | Cleans up resources in deleted namespaces |

`kubectl apply` only records intent. The controller-manager is what turns a
Deployment with `replicas: 2` into two actual Pod objects.

### kubelet on the control plane

Even the control plane runs a kubelet, because kubelet is what starts the static
pods. It also registers the node and reports its status.

---

## Worker components

### kubelet

The node agent. It is not a container; it is a systemd service on the host.

- Watches the API server for Pods bound to its node.
- Calls the CRI (containerd) to pull images and start containers.
- Runs liveness and readiness probes by asking containerd to exec into the
  container.
- Reports node and pod status back to the API server every few seconds
  (heartbeats and `Lease` objects). Miss enough of them and the node controller
  marks the node `NotReady`.
- Mounts volumes (CSI) and configures the pod sandbox network by calling the CNI
  plugin.

kubelet's config on this cluster is `/etc/kubernetes/kubelet.conf` plus
`/var/lib/kubelet/config.yaml`; its certificate is issued during `kubeadm init`
or `kubeadm join`.

### containerd

The container runtime, reached over the CRI gRPC socket
(`/run/containerd/containerd.sock`).

- Pulls images from registries and stores them in its content store.
- Unpacks layers into snapshots (overlayfs, which is why the `overlay` module is
  loaded).
- Creates the pod sandbox (the pause container, which holds the network
  namespace) and then the app containers inside it.
- Delegates the actual process creation to `runc`.

`SystemdCgroup = true` matters here: containerd must put containers in systemd
cgroups, matching kubelet's cgroup driver. When the two disagree — kubelet using
systemd and containerd using cgroupfs — the node shows a misleading
"failed to create container" style error and refuses to run pods.

### kube-proxy

Runs as a DaemonSet on every node. It does not proxy traffic in userspace by
default; it programs **iptables** rules.

- Every Service gets a virtual IP (ClusterIP) that no interface owns.
- kube-proxy writes NAT rules so traffic to that VIP is DNATed to one of the
  ready pod IPs.
- For `type: NodePort`, it adds a rule that catches traffic on the node's port
  (30080 in this lab) and redirects it to the Service, then to a pod.
- It also load-balances across endpoints, using random selection per connection.

The endpoint list comes from the EndpointSlice controller, so a pod that fails
its readiness probe is removed from the rotation automatically.

### flanneld

The CNI plugin, running as the `kube-flannel-ds` DaemonSet in the `kube-flannel`
namespace. Details in the next section.

---

## How Flannel connects pods across nodes

Flannel solves two problems: giving each pod a unique IP, and getting packets
from one node's pod subnet to another node's pod subnet.

### 1. Subnet allocation

The cluster was initialised with `--pod-network-cidr=10.244.0.0/16`, and
Flannel's default config uses that same range. Flannel carves it into `/24`
blocks and assigns one block per node, in the order the nodes registered:

- control plane: `10.244.0.0/24`
- worker: `10.244.1.0/24`

Flannel records which node owns which block inside the cluster, so the
assignment survives restarts. Every pod on the worker gets an address out of its
node's block, which is why `kubectl get pods -o wide` shows the two nginx
replicas with `10.244.1.x` addresses.

### 2. VXLAN encapsulation

Flannel creates a `flannel.1` network device on each node (a VXLAN tunnel
endpoint) and programs:

- a **route** for the other node's subnet via `flannel.1`
- an **ARP entry** mapping the other node's tunnel IP to its MAC
- a **forwarding database entry** mapping that MAC to the other node's private
  IP (`172.31.x.x`) and UDP port `8472`

A packet from a pod on the control plane (`10.244.0.5`) to a pod on the worker
(`10.244.1.5`) travels like this:

```text
pod 10.244.0.5
  │  default route -> cni0 bridge
  ▼
host routing table: 10.244.1.0/24 via flannel.1
  │
  ▼
VXLAN encap: original frame + VXLAN header + UDP 8472
  outer src <CP_PRIVATE_IP> -> dst <WORKER_PRIVATE_IP>
  │
  ▼
AWS network (allowed by the security group rule: UDP 8472 from 172.31.0.0/16)
  │
  ▼
worker receives UDP 8472, decapsulates, delivers to 10.244.1.5
```

The reverse path is symmetric, using the worker's own `flannel.1` and its route
back to `10.244.0.0/24`.

### 3. Why the security group rule is not optional

VXLAN traffic is just UDP to port 8472 between the two **private** IPs. If the
security group does not allow that, pods on different nodes cannot talk even
though both nodes look `Ready` and both have pod IPs. This is the failure mode
that looks like "the cluster is up but Services time out": the routing and the
encapsulation are fine, and the packets die at the security group.

### 4. MTU

VXLAN adds 50 bytes of overhead, so Flannel sets the pod interface MTU lower
than the instance's MTU (typically 1450 when the ENI MTU is 1500). If the MTU is
wrong, small requests like `curl /` work while large responses hang — a classic
"works until it doesn't" symptom. The stock manifest handles this automatically;
it only becomes a problem if the manifest is hand-edited.

### 5. What Flannel does not do

Flannel is a routing plugin. It does not implement NetworkPolicy, and it does
not provide Service load balancing (that is kube-proxy's job). Pods can talk to
each other freely, which is fine for a lab and not fine for anything
multi-tenant.

---

## The path of `kubectl apply -f manifests/nginx.yaml`

1. `kubectl` reads `~/.kube/config` (a client certificate), connects to
   `https://<MASTER_PRIVATE_IP>:6443`, and sends the objects.
2. The API server authenticates the certificate, authorizes it as
   `system:masters`, runs admission, and writes the Deployment and Service to
   etcd.
3. The Deployment controller creates a ReplicaSet; the ReplicaSet controller
   creates two Pods with empty `nodeName`.
4. The scheduler filters nodes (the control plane is tainted, so the worker wins)
   and binds both Pods to the worker.
5. The worker's kubelet sees the bound Pods, asks containerd to pull
   `nginx:1.27-alpine`, sets up a pod sandbox, calls the CNI plugin for an IP,
   and starts the container.
6. kubelet reports the Pods as `Running`; readiness probes pass and the
   EndpointSlice controller adds both pod IPs to the Service's endpoints.
7. kube-proxy on each node programs iptables rules for the ClusterIP and the
   NodePort, pointing at those two endpoints.

---

## The path of a NodePort request

```text
curl http://<WORKER_PUBLIC_IP>:30080
  │
  ▼ security group: TCP 30080 allowed from <MY_IP>
worker ENI
  │
  ▼ iptables KUBE-NODEPORTS: DNAT 30080 -> Service VIP:80
  │
  ▼ iptables KUBE-SERVICES: pick one endpoint (10.244.1.5 or 10.244.1.6)
  │
  ▼ local pod, or VXLAN to the other node if the endpoint is remote
nginx replies, SNAT rewrites the source back to the worker's IP
```

Because both replicas are on the worker, this particular request never crosses
the VXLAN tunnel. If a third replica were scheduled on the control plane (after
removing the taint), roughly half the NodePort requests would be forwarded over
VXLAN to `10.244.0.x` instead.

---

## Ports and credentials

| Port | Protocol | Component | Who connects |
| --- | --- | --- | --- |
| 6443 | TCP | kube-apiserver | kubectl, kubelets, scheduler, controller-manager |
| 2379/2380 | TCP | etcd | kube-apiserver (client), peers (peer) |
| 10250 | TCP | kubelet | kube-apiserver (logs, exec, port-forward) |
| 10257 | TCP | controller-manager | metrics, localhost |
| 10259 | TCP | scheduler | metrics, localhost |
| 8472 | UDP | flanneld (VXLAN) | other nodes' flanneld |
| 30000–32767 | TCP | kube-proxy (NodePort) | external clients |

Credentials written by `kubeadm` (never commit these):

| Path | What it is |
| --- | --- |
| `/etc/kubernetes/pki/ca.crt` / `ca.key` | Cluster CA; the key can mint any identity |
| `/etc/kubernetes/pki/apiserver.crt` / `.key` | API server serving certificate |
| `/etc/kubernetes/admin.conf` | Cluster-admin kubeconfig (client cert + key) |
| `/etc/kubernetes/kubelet.conf` | kubelet's client credential |
| `/etc/kubernetes/bootstrap-kubelet.conf` | Bootstrap token credential, used once at join |
| `/var/lib/kubelet/pki/kubelet-client-current.pem` | Rotated kubelet client cert |

`ca.key` and `admin.conf` are the two files that would let someone else own the
cluster. They stay on the control plane, out of git, and out of chat.

---

## What this architecture cannot survive

Worth stating plainly, because the diagram is neat and the reality is not:

- **Control plane instance stops** → API server gone → no scheduling, no
  `kubectl`, no new pods. Existing pods on the worker keep running because
  kubelet and containerd do not need the API server to keep containers alive.
- **Worker stops** → both nginx replicas disappear; the Deployment controller
  cannot reschedule them anywhere, because the only other node is tainted.
- **etcd volume lost** → cluster state is gone. There is no snapshot and no
  second member.
- **Security group misconfigured** → the cluster looks healthy and silently
  cannot route or accept joins, depending on which port was closed.

Fixing any of these means multiple control planes behind a load balancer, etcd
across AZs, at least two workers, and real backups. That is EKS, or a much larger
`kubeadm` build than this lab.
