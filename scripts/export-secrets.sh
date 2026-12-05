#!/usr/bin/env bash
# Exports the Secrets the k3s migration carries over (docs/k3s-migration.md, step 1) into ONE JSON
# List, with what a new cluster must not inherit stripped (uid, resourceVersion, timestamps, owner
# references, managed fields). Helm ownership labels and cert-manager annotations are KEPT: Helm adopts
# a Secret that carries them (monitoring-grafana keeps its admin password) and cert-manager reuses
# workload-ca-keypair's key (rotationPolicy: Never), which is what keeps AWS trusting the CA.
#
# Run against the OLD cluster, from the Mac. Nothing is printed but the file:
#   KUBECONFIG=<old cluster> scripts/export-secrets.sh > secrets-$(date +%Y%m%d).json
#   chmod 600 secrets-*.json      # and keep it off any synced or shared folder
# Restore (new cluster, namespaces first): kubectl apply -f secrets-YYYYMMDD.json
set -euo pipefail

SECRETS=(
  cert-manager/workload-ca-keypair      # the CA AWS IAM Roles Anywhere trusts: never regenerate it
  cloudflared/cloudflared-token
  default/checkout-gateway-secret
  devops-tools/aws-rolesanywhere-config
  devops-tools/devops-agent-secret
  devops-tools/devops-vm-agent-tokens   # also on the Mac, in the devops-vm-agent playbook vars
  devops-tools/github-token-secret
  devops-tools/llm-api-key-secret
  devops-tools/orders-api-secret
  headlamp/oidc
  monitoring/alertmanager-secrets
  monitoring/monitoring-grafana         # chart-made admin password, adopted by Helm on restore
  oauth2-proxy/oauth2-proxy-secrets
  oauth2-proxy/oauth2-proxy-allowed-emails  # who may log in (emails.txt); was a ConfigMap, lost 2026-12-04
  postgresql/pg-devops-agent            # CloudNativePG role passwords (2026-12-05): same values as
  postgresql/pg-sample-app              #   devops-agent-secret / orders-api-secret DB_PASSWORD
  valkey/valkey-users                   # Valkey's default user (2026-12-05: replaced redis/redis-secret)
  sample-apps/checkout-gateway-secret
  sample-apps/loadgen-secret
  sample-apps/orders-api-secret
)

for s in "${SECRETS[@]}"; do
  kubectl -n "${s%%/*}" get secret "${s#*/}" -o json
done | python3 -c '
import json, sys
text, dec, items, i = sys.stdin.read(), json.JSONDecoder(), [], 0
while True:
    rest = text[i:].lstrip()
    if not rest:
        break
    obj, n = dec.raw_decode(rest)
    i = len(text) - len(rest) + n
    md = obj["metadata"]
    for k in ("uid", "resourceVersion", "creationTimestamp", "managedFields", "ownerReferences", "generation"):
        md.pop(k, None)
    (md.get("annotations") or {}).pop("kubectl.kubernetes.io/last-applied-configuration", None)
    items.append(obj)
sys.stderr.write("exported %d secrets from namespaces: %s\n" % (len(items), " ".join(sorted({o["metadata"]["namespace"] for o in items}))))
json.dump({"apiVersion": "v1", "kind": "List", "items": items}, sys.stdout, indent=1)
'
