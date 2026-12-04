# Migrating the cluster to k3s on the Raspberry Pis

Decided 2026-12-01 by the owner:

1. **The VMs retire.** master2-vm and master3-vm share one hypervisor, which was off for 66 h on
   2026-11-21..23 and again on 2026-12-01 morning, taking etcd's quorum and the API with it.
2. **One k3s server, master1-raspi, server only** (taint, no workloads; SQLite instead of a 3-member
   etcd whose slow SD-card member caused the 2026-11 control-plane churn). Agents: worker1-raspi,
   worker2-raspi.
3. **Big bang in one window**, about 1 to 2 hours. The VMs' control plane is left alone until k3s is
   verified, as the rollback, but it needs the hypervisor up.
4. **Teleport is reinstalled from nothing** (from GitOps, same cluster name `teleport.annasik.cloud`).

Who does what: the owner runs everything that needs SSH or the node tokens, from the Mac (this
repository's rule; the agent's machine has no SSH key). The agent side (Claude, on worker2-raspi)
prepares the files, takes the database dump, and drives kubectl verification during the window.

## What does not survive a rebuild (why each step exists)

Nothing in Git describes these today, so they are restored by hand or added to GitOps first
(`gitops-devops-ai-manifest`, branch `k3s`):

| Thing | Was | On k3s |
|---|---|---|
| MetalLB, pool `primary` = 10.10.10.200/32 | Kubespray add-on | GitOps `apps/dev/infra` |
| ingress-nginx 4.15.1, release `nginx-ingress` | manual `helm install` | GitOps `apps/dev/infra` |
| cert-manager v1.20.2 + `selfsigned-issuer`, `workload-ca`, `workload-ca-issuer` | manual | GitOps `apps/dev/infra` |
| cloudflared (2 replicas, token Secret) | manual Deployment | GitOps `apps/dev/systems/cloudflared` |
| Redis (Bitnami 20.13.4, `redis-secret`) | manual Helm | **Valkey** (2026-12-05), GitOps `apps/dev/systems/valkey`, Secret `valkey/valkey-users` |
| Teleport 18.11.9 | manual Helm | GitOps `apps/dev/systems/teleport` (fresh) |
| CoreDNS, metrics-server | Kubespray | built into k3s |
| local-path | Kubespray | **disabled in k3s** (`disable: local-path`, 2026-12-04); a provisioner must come from elsewhere before Postgres, Grafana and Headlamp PVCs bind |
| 17 Secrets (tokens, keys, the Roles Anywhere CA) | `kubectl create` | `scripts/export-secrets.sh`, restored by hand |
| Postgres (Bitnami chart) and its data (`devops_agent`, `sample_app`) | local-path PV on worker2 | **CloudNativePG** (2026-12-05), Cluster `postgresql/postgresql`, roles `devops_agent` / `sample_app` (Secrets `pg-devops-agent`, `pg-sample-app`); data by `pg_dump` / `pg_restore` |

Grafana's dashboards come from Git; its PV only held preferences. Prometheus and Loki are emptyDir
by choice. Redis is a 24 h conversation cache and starts empty.

## Steps

### 0. Before the window (no impact)
- Merge nothing yet. Read the `k3s` branch of `gitops-devops-ai-manifest` (`apps/dev/infra`, the
  three new systems, `clusters/dev/infra.yaml`).
- On the Mac: `cd kubespray && ansible-playbook -i ../inventory/homelab/k3s.ini ../inventory/homelab/k3s.yml --syntax-check`.

### 1. Backups (old cluster, API up)
- **Secrets**, on the Mac: `KUBECONFIG=<old> scripts/export-secrets.sh > secrets-YYYYMMDD.json && chmod 600 secrets-*.json`.
  It must say `exported 17 secrets`.
- **Postgres**, by the agent side (worker2): `pg_dump -Fc` of `devops_agent` and `sample_app`, plus
  `pg_dumpall --globals-only`, into `~/k3s-migration-backup/` (taken 2026-12-01 09:23 as a first copy;
  take a fresh one at the start of the window). Copy them to the Mac too.

### 2. Stop the old cluster's writers
- `flux suspend kustomization --all -A` and `flux suspend helmrelease --all -A` (old cluster), so it
  does not reconcile while its nodes leave.

### 3. Take the Pis out of the old cluster (from the Mac, in kubespray/)
```
ansible-playbook -i $INV remove-node.yml -b -e node=worker1-raspi,worker2-raspi -e skip_confirmation=yes
ansible-playbook -i $INV remove-node.yml -b -e node=master1-raspi -e skip_confirmation=yes
```
remove-node drains, removes master1's etcd member (the VMs keep a 2-member etcd, the rollback) and
resets each node. The reset does NOT delete `/opt/local-path-provisioner`, so the old PV data stays
on disk.

### 4. Install k3s
```
ansible-playbook -i ../inventory/homelab/k3s.ini ../inventory/homelab/k3s.yml -b
```
The kubeconfig is `../inventory/homelab/artifacts/k3s.yaml` (server `https://10.10.10.2:6443`).
Copy it to worker2-raspi as `~/.kube/config` (`scp ... worker2-raspi:.kube/config`, mode 600) so
the agent side can verify. Check: three nodes Ready; `kubectl get sc` is empty (k3s' local-path is disabled).

### 5. Secrets, then Flux
1. Namespaces: `for n in cert-manager cloudflared devops-tools headlamp monitoring oauth2-proxy postgresql valkey sample-apps; do kubectl create namespace $n; done`
2. `kubectl apply -f secrets-YYYYMMDD.json`
3. Merge the `k3s` branch into `main`, then bootstrap Flux on the new cluster. This repository's
   Flux path is `clusters/dev/flux-system` (what `gotk-sync.yaml` says), NOT `clusters/dev`, so the
   two files beside it are applied by hand once — Flux does not read them:
   `flux bootstrap github --owner=nvlannasik --repository=gitops-devops-ai-manifest --branch=main --path=clusters/dev/flux-system --personal`
   `kubectl apply -f clusters/dev/infra.yaml -f clusters/dev/apps.yaml` (in gitops-devops-ai-manifest)
4. Watch: `flux get kustomizations -A` until `infra-controllers`, `infra-configs` and both `apps`
   are Ready. `kubectl -n nginx-ingress get svc` must show 10.10.10.200.

### 6. Restore Postgres
When `kubectl -n postgresql get cluster postgresql` says healthy: CloudNativePG has already created
both databases and roles (`devops_agent` by initdb, `sample_app` by a managed role and a Database).
Restore each dump into its own database as its own role, through the instance's local socket:
`kubectl -n postgresql exec -i postgresql-1 -c postgres -- pg_restore -U postgres --no-owner --role=<role> -d <db> < <db>-*.dump`
(role = database name). Restart the agent so it re-reads its
memory: `kubectl -n devops-tools rollout restart deploy/devops-ai-agent`.

### 7. Verify (the window ends here)
- Agent: `/healthz` 200, the dashboard's incident list shows the old incidents, Slack mention answers.
- `workload-cert` Ready and `aws_signing_helper` gets credentials (bench's credential_process works).
- Node agents: `vm_hosts` heartbeats from the three Pis within 5 min (they post to 10.10.10.200).
- Public hosts through cloudflared answer.

### 8. After the window
- Node agents' journal unit: `ansible-playbook -i ../inventory/homelab/k3s.ini ../inventory/homelab/devops-vm-agent.yml -b`
  (k3s.ini sets `journal_units` to `k3s.service` / `k3s-agent.service`).
- Retire the VMs (power off; their tokens can be dropped from `devops-vm-agent-tokens`).
- Agent follow-ups: the control-plane playbook, `control_plane_balance` and host-watch's etcd quorum
  assume kubeadm static pods and etcd.service; bench C15 does too.

## Rollback (until step 8)
k3s off on the three Pis (`k3s-uninstall.sh` on master1, `k3s-agent-uninstall.sh` on the workers),
then rejoin them with the procedures in README §4.4 (workers) and §4.6 (control plane). The old
Secrets and PV data are still in place. Needs the VMs up.
