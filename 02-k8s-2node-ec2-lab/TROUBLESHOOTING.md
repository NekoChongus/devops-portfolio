# Troubleshooting

Every problem below is one I actually hit while building this cluster. They are
ordered roughly the way they happened: bootstrapping the instances first, then
`kubeadm init`, then the worker join, then day-two checks.

## Quick index

| # | Symptom | Cause | Fix |
| --- | --- | --- | --- |
| 1 | User data ran but nothing was installed; no `httpd`, no packages | First line of the script was not exactly `#!/bin/bash`, or user data only runs on first boot | Correct the first line, then run the script manually or rebuild the instance |
| 2 | `Connection refused` vs `Connection timed out` | Refused = packet arrived, nothing listening / actively rejected. Timed out = silently dropped, usually a security group or route | Check the process first for refused, check the security group first for timed out |
| 3 | `kubeadm init` preflight: `Port 6443 is in use`, `FileAvailable--etc-kubernetes-manifests-... already exists` | The node is already a control plane, or a previous init half-finished | Confirm with `kubectl get nodes`; rebuild with `kubeadm reset -f` |
| 4 | Worker joined but kubelet crashes or the node never registers; `kubelet` is `v1.29.x` on a `v1.36` cluster | Worker installed Kubernetes from the wrong minor-version apt repo | Reinstall all three packages from `v1.36`, or reset and redo `common.sh` |
| 5 | SSH dropped during `apt install`, now every apt command fails with dpkg errors | dpkg was interrupted mid-configure and holds a lock / half-written state | `dpkg --configure -a`, `apt-get install -f`; use `tmux` next time |
| 6 | `kubeadm join` preflight: `/proc/sys/net/ipv4/ip_forward contents are not set to 1` | `common.sh` was skipped on the worker, or the sysctl did not persist | `sysctl -w net.ipv4.ip_forward=1` and re-run `common.sh` |
| 7 | `kubeadm join` times out reaching `<MASTER_PRIVATE_IP>:6443` | Security group rule for 6443 allows a *different* security group instead of this one or the VPC CIDR | Fix the rule source, verify with `nc -z` / `curl` |
| 8 | `kubectl` on the worker: `The connection to the server localhost:8080 was refused` | No kubeconfig on the worker, so the client falls back to a default local endpoint | Run `kubectl` on the control plane, or install a kubeconfig deliberately |
| 9 | `kubectl get nodes` shows `NotReady` | No CNI installed yet, so the node has no pod network | Apply the Flannel manifest and wait for the DaemonSet |

---

## 1. EC2 user data did not run, so nothing was installed

**Symptom**

I put a bootstrap script in the instance's user data, launched the instance, and
afterwards `httpd` was not installed, `apt` had not run, and
`/var/log/cloud-init-output.log` showed no trace of my script.

**Cause**

Two separate mistakes, both about user data being a one-shot mechanism:

1. The first line was not exactly `#!/bin/bash`. A leading blank line, a UTF-8
   BOM, an invisible character from copy-paste, or leading spaces all make the
   kernel treat the file as an unknown format, so cloud-init never executes it.
   The first line must be exactly:

   ```bash
   #!/bin/bash
   ```

   with no whitespace before it and no trailing spaces.

2. User data runs **only on the first boot** of an instance. Editing the user
   data of a running instance does nothing at all — it is not re-executed on
   reboot either, because cloud-init records that it already ran.

**Fix**

- For a script that already ran (or failed) on a live instance, run it by hand:

  ```bash
  sudo bash /var/lib/cloud/instance/user-data.txt
  ```

  or paste the commands directly into the shell.

- Check what cloud-init did:

  ```bash
  sudo cat /var/log/cloud-init-output.log
  sudo cloud-init status --long
  ```

- To re-run user data on purpose (destructive to any manual changes):

  ```bash
  sudo cloud-init clean --logs --seed
  sudo reboot
  ```

- If the instance is worthless at this point, terminate it and launch a new one
  with the corrected script.

**Prevention**

I stopped relying on user data for anything critical. The scripts in `scripts/`
are the source of truth now, and user data (if used at all) only does things
like installing `tmux` and `unzip`. Anything that must be exact is run by hand,
where I can read the output.

---

## 2. `Connection refused` vs `Connection timed out`

**Symptom**

The same port check produced two different errors on two different attempts, and
I initially treated them as the same problem.

**Cause**

They point at different layers:

| Error | What it means | Where to look |
| --- | --- | --- |
| `Connection refused` | The TCP SYN reached the host and something actively rejected it, or the host sent RST because nothing is listening on that port | Is the service running? `sudo ss -lntp \| grep <port>`. Is kubelet up? `systemctl status kubelet` |
| `Connection timed out` / `i/o timeout` | The SYN was dropped. Nothing answered at all | Security group, network ACL, route table, wrong IP, instance stopped |
| `No route to host` | Routing/ARP failure | Subnet, route table, wrong subnet |

**Fix**

- Refused on 6443 from the worker: check on the control plane first.

  ```bash
  sudo ss -lntp | grep 6443
  sudo systemctl status kubelet
  sudo crictl ps | grep kube-apiserver
  ```

  If nothing is listening, the API server static pod is not running; the problem
  is local, not the firewall.

- Timed out on 6443 from the worker: the security group is the prime suspect.
  See issue 7.

- Test from the worker without needing extra tools:

  ```bash
  timeout 5 bash -c '>/dev/tcp/<MASTER_PRIVATE_IP>/6443' && echo open || echo blocked
  ```

**Prevention**

`scripts/worker.sh` does exactly this probe before running `kubeadm join`, so
the error appears in five seconds with a hint about security groups instead of
after a long timeout.

---

## 3. `kubeadm init` preflight errors on an existing control plane

**Symptom**

```text
[ERROR Port-6443]: Port 6443 is in use
[ERROR Port-10259]: Port 10259 is in use
[ERROR Port-10257]: Port 10257 is in use
[ERROR FileAvailable--etc-kubernetes-manifests-kube-apiserver.yaml]:
  /etc/kubernetes/manifests/kube-apiserver.yaml already exists
[ERROR FileAvailable--etc-kubernetes-manifests-etcd.yaml]: ... already exists
```

**Cause**

The node is already a control plane, or an earlier `kubeadm init` got far enough
to write the static pod manifests and start the control plane containers but did
not finish. The ports are in use because the existing static pods are running.

**Fix**

First, find out whether there is a working cluster worth keeping:

```bash
sudo kubectl --kubeconfig /etc/kubernetes/admin.conf get nodes
sudo kubectl --kubeconfig /etc/kubernetes/admin.conf get pods -n kube-system
```

- **Healthy cluster:** do not re-init. Re-initialising is not how you "fix" a
  running control plane. If the kubeconfig is missing, just copy `admin.conf`
  again (see `scripts/master.sh`).
- **Broken or unwanted cluster:** rebuild the node.

  ```bash
  sudo kubeadm reset -f
  sudo rm -rf /etc/kubernetes /var/lib/etcd /etc/cni/net.d /var/lib/cni
  sudo ip link delete cni0 2>/dev/null || true
  sudo ip link delete flannel.1 2>/dev/null || true
  rm -rf ~/.kube
  sudo systemctl restart containerd
  ```

  Then run `scripts/master.sh` again.

`kubeadm reset -f` does **not** delete etcd data by default on all versions, so
the explicit `/var/lib/etcd` removal matters if the old cluster state should not
come back.

**Prevention**

`scripts/master.sh` checks for `/etc/kubernetes/admin.conf` and refuses to run,
printing both options above instead of letting preflight fail messily.

---

## 4. Worker installed the wrong Kubernetes minor version

**Symptom**

The worker joined, but the node never became healthy. On the worker:

```console
$ kubelet --version
Kubernetes v1.29.x
$ kubeadm version -o short
v1.29.x
```

while the control plane was `v1.36.x`. kubelet logged errors about the
kubelet config or API compatibility and the node was flaky or absent from
`kubectl get nodes`.

**Cause**

I reused an old apt source line (or an old install command) that pointed at a
different `pkgs.k8s.io` minor channel. `apt install kubelet` then installed the
newest version *in that repo*, which was `v1.29`. Kubernetes supports kubelets
that are a few minor versions **older** than the API server, but never newer, and
seven minors apart (1.29 vs 1.36) is far outside the supported skew. The
mismatched kubelet also does not understand the config written by the newer
`kubeadm`.

**Fix**

Check what is installed and where it came from:

```bash
dpkg -l | grep -E 'kube(let|adm|ctl)'
apt-cache policy kubelet
cat /etc/apt/sources.list.d/kubernetes.list
```

On the worker, align everything to the control plane's minor version:

```bash
sudo apt-mark unhold kubelet kubeadm kubectl

# Point at the correct channel
echo 'deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.36/deb/ /' \
  | sudo tee /etc/apt/sources.list.d/kubernetes.list

sudo apt-get update
sudo apt-get install -y kubelet kubeadm kubectl
sudo apt-mark hold kubelet kubeadm kubectl

sudo systemctl daemon-reload
sudo systemctl restart kubelet
```

If the node already joined with the wrong version, reset it first, then
reinstall, then re-run `scripts/worker.sh` with a fresh join command:

```bash
sudo kubeadm reset -f
```

The cleanest path is simply to terminate the worker and rebuild it with
`scripts/common.sh`, which takes the version from `KVER` so this cannot drift.

**Prevention**

- `KVER` is a single variable at the top of `scripts/common.sh`, so both nodes
  read the same value.
- `apt-mark hold` prevents an unrelated `apt upgrade` from moving kubelet ahead
  of the control plane.
- Compare `kubeadm version -o short` on both nodes before joining.

---

## 5. SSH dropped mid `apt install`, leaving dpkg broken

**Symptom**

The SSH session died while `apt-get install` was running. Every later apt
command failed with something like:

```text
E: dpkg was interrupted, you must manually run 'sudo dpkg --configure -a' to correct the problem.
E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 1234 (apt-get)
```

**Cause**

The package manager was killed between unpacking and configuring. dpkg's
database is in an intermediate state, and the stale lock file may still exist
even though no apt process is running.

**Fix**

```bash
# 1. Make sure no apt/dpkg process is actually running
ps aux | grep -E '[a]pt|[d]pkg'

# 2. Finish the interrupted configuration
sudo dpkg --configure -a

# 3. Repair dependencies
sudo apt-get install -f

# 4. Then retry the original install
sudo apt-get update
sudo apt-get install -y kubelet kubeadm kubectl
```

Only if step 1 shows **no** process, remove stale locks:

```bash
sudo rm -f /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/cache/apt/archives/lock
sudo dpkg --configure -a
```

Deleting a lock that a live process holds corrupts the package database, so
never do this without checking.

**Prevention**

- Run long installs inside `tmux`:

  ```bash
  tmux new -s k8s
  # detach with Ctrl-b then d, reattach with: tmux attach -t k8s
  ```

- Use a lock timeout so concurrent unattended-upgrades does not fail the run:

  ```bash
  sudo apt-get -o DPkg::Lock::Timeout=120 install -y containerd.io
  ```

  `scripts/common.sh` wraps every apt call this way.

- Enable SSH keepalives in `~/.ssh/config`:

  ```
  Host *
      ServerAliveInterval 30
      ServerAliveCountMax 4
  ```

---

## 6. `kubeadm join` preflight: `ip_forward` is not 1

**Symptom**

```text
[ERROR FileContent--proc-sys-net-ipv4-ip_forward]: /proc/sys/net/ipv4/ip_forward contents are not set to 1
error execution phase preflight: [preflight] Some fatal errors occurred
```

**Cause**

`scripts/common.sh` was not run on the worker, or it ran but the sysctl was not
persisted (for example, the file was written before `br_netfilter` was loaded,
so the bridge keys failed and `sysctl --system` aborted early). Without IP
forwarding, the node cannot route pod traffic between nodes, so kubeadm refuses
to join it.

**Fix**

```bash
# Immediate fix
sudo sysctl -w net.ipv4.ip_forward=1

# Persist it
echo 'net.ipv4.ip_forward = 1' | sudo tee /etc/sysctl.d/99-kubernetes-cri.conf
sudo sysctl --system

# Verify
sysctl net.ipv4.ip_forward   # must print: net.ipv4.ip_forward = 1
```

Then re-run the join:

```bash
sudo bash scripts/worker.sh 'kubeadm join <MASTER_PRIVATE_IP>:6443 --token <TOKEN> --discovery-token-ca-cert-hash sha256:<HASH>'
```

**Prevention**

`scripts/worker.sh` checks `net.ipv4.ip_forward` (and `br_netfilter`, swap and
containerd) before invoking kubeadm, and prints the exact fix for whichever
check failed.

---

## 7. `kubeadm join` times out reaching the API server on 6443

**Symptom**

```text
error execution phase preflight: couldn't validate the identity of the API Server:
Get "https://<MASTER_PRIVATE_IP>:6443/api/v1/namespaces/kube-public/configmaps/cluster-info?timeout=10s":
dial tcp <MASTER_PRIVATE_IP>:6443: i/o timeout
```

**Cause**

The security group inbound rule for 6443 had the wrong **source**. It pointed at
a different security group — one that was not attached to these instances, or
was attached in another VPC — instead of this security group itself or the VPC
CIDR. A security-group-to-security-group rule only matches ENIs that actually
have that group attached in the same VPC, so the worker's SYNs were dropped and
kubeadm saw a timeout rather than a rejection.

A related cause: the rule existed but on a *different* security group than the
one attached to the instances, so it was never evaluated.

**Fix**

In the EC2 console, edit the inbound rule for TCP 6443:

- **Type:** Custom TCP
- **Port:** 6443
- **Source:** the same security group (`sg-xxxxxxxx`) that is attached to both
  instances, **or** the VPC CIDR (`172.31.0.0/16`)

Do not use `0.0.0.0/0` for 6443.

Verify from the worker before retrying:

```bash
# Raw TCP check
timeout 5 bash -c '>/dev/tcp/<MASTER_PRIVATE_IP>/6443' && echo open || echo blocked

# HTTP check (certificate is not trusted by the worker's CA yet, so -k)
curl -k -m 5 https://<MASTER_PRIVATE_IP>:6443/healthz
# expected: ok
```

Confirm where the instances really are:

```bash
# On both nodes
hostname -I
ip -4 addr show
```

If the private IPs are not in `172.31.0.0/16`, the VPC is not the default one and
the rule's CIDR must be changed to match the actual VPC range.

**Prevention**

- Use one shared security group for both nodes, with a self-referencing rule for
  the node-to-node ports (6443, 10250, UDP 8472).
- `scripts/worker.sh` probes 6443 before joining and names the security group as
  the likely cause.

---

## 8. `kubectl` on the worker: `localhost:8080 connection refused`

**Symptom**

```console
$ kubectl get nodes
The connection to the server localhost:8080 was refused - did you specify the right host or port?
```

**Cause**

There is no kubeconfig on the worker. `kubectl` looks at `$KUBECONFIG`,
`~/.kube/config`, and then falls back to `localhost:8080` — a legacy default
that has nothing to do with the cluster. `kubeadm join` deliberately does not
copy `admin.conf` to the worker, because that file is a cluster-admin credential.

**Fix**

Run `kubectl` on the control plane:

```bash
ssh -i ~/.ssh/<KEY>.pem ubuntu@<MASTER_PUBLIC_IP>
kubectl get nodes
```

If a client is genuinely needed on the worker, copy a credential deliberately
and keep it at mode `0600`:

```bash
# On the control plane, to the worker
scp /etc/kubernetes/admin.conf ubuntu@<WORKER_PRIVATE_IP>:~/.kube/config

# On the worker
chmod 600 ~/.kube/config
```

I did not do this in the lab: `admin.conf` is equivalent to root on the cluster,
and one copy on one host is easier to reason about. A better long-term option is
a dedicated ServiceAccount with limited RBAC, but that is beyond this lab.

**Prevention**

Treat "run kubectl on the master" as the rule. If `kubectl` ever reports
`localhost:8080`, the problem is missing credentials, not a broken cluster —
`curl -k https://<MASTER_PRIVATE_IP>:6443/healthz` will confirm the API server is
fine.

---

## 9. Nodes stay `NotReady` until a CNI is installed

**Symptom**

```console
$ kubectl get nodes
NAME          STATUS     ROLES           AGE   VERSION
ip-172-...    NotReady   control-plane   3m    v1.36.x
ip-172-...    NotReady   <none>          1m    v1.36.x
```

**Cause**

kubelet reports `NetworkReady=false` until a CNI plugin configures pod
networking. Without pod IPs, the node cannot run pods, so it is marked
`NotReady`. This is the expected state between `kubeadm init` and installing
Flannel — it is not a broken node.

Confirm it:

```bash
kubectl describe node <NODE_NAME> | grep -A3 -i 'NetworkUnavailable\|Ready'
sudo journalctl -u kubelet -n 50 --no-pager | grep -i 'network plugin\|cni'
# typical: "container runtime network not ready: NetworkReady=false
#           reason:NetworkPluginNotReady message:Network plugin returns error: cni plugin not initialized"
```

**Fix**

Install the CNI from the control plane:

```bash
kubectl apply -f https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml
kubectl -n kube-flannel get pods -o wide -w
```

Then re-check:

```bash
kubectl get nodes -w
```

`scripts/master.sh` applies Flannel immediately after `kubeadm init`, so this
state only lasts as long as the image pull. On the worker, the node goes
`Ready` once its own `kube-flannel-ds` pod starts.

**Prevention**

Remember the order: **init → CNI → join → workload**. A worker joined before
Flannel is installed will also sit `NotReady`; it recovers on its own once the
DaemonSet reaches it.

---

## Diagnostic cheat sheet

```bash
# Node conditions and events
kubectl describe node <NODE_NAME>
kubectl get events -A --sort-by=.lastTimestamp | tail -n 30

# kubelet (the first place to look for almost everything)
sudo systemctl status kubelet
sudo journalctl -u kubelet -n 100 --no-pager
sudo journalctl -u kubelet -f

# containerd
sudo systemctl status containerd
sudo journalctl -u containerd -n 100 --no-pager
sudo crictl ps -a
sudo crictl logs <CONTAINER_ID>

# Control plane static pods
sudo ls -l /etc/kubernetes/manifests/
sudo crictl ps | grep -E 'kube-apiserver|etcd|kube-scheduler|kube-controller'

# Certificates and kubeconfigs (do not commit or share)
sudo ls -l /etc/kubernetes/pki/
sudo kubectl --kubeconfig /etc/kubernetes/admin.conf get nodes

# Networking
ip -4 addr show
ip route
sudo iptables -t nat -L KUBE-SERVICES -n | head
sudo bridge fdb show dev flannel.1

# Versions must line up
kubeadm version -o short
kubelet --version
kubectl version --client
apt-cache policy kubelet kubeadm kubectl
```

When pasting logs into an issue or chat, strip anything that looks like a token,
a certificate hash, a private IP, or a kubeconfig. `admin.conf` contains a
client certificate and key: never paste it anywhere.
