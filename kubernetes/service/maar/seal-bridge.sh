#!/usr/bin/env bash
# Seal the llm-bridge client credentials for MAAR's AI routes into maar-secret and apply it:
# MAAR_AI_BRIDGE_TOKEN (the bridge's bearer token) and MAAR_AI_BRIDGE_CERT (its self-signed certificate, which the
# server pins as its only trust root). Run it on the Mac mini, where llm-bridge keeps both under ~/.config/llm-bridge;
# the token goes from that file straight into kubeseal and is never printed or passed as an argument.
#   bash ~/dev/manifest/kubernetes/service/maar/seal-bridge.sh
# Then list both in secretEnv in kubernetes/apps/maar/values.yaml (after this, never before) and commit both files.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
dir="${LLM_BRIDGE_CONFIG:-$HOME/.config/llm-bridge}"
[[ -s "$dir/token" && -s "$dir/tls.crt" ]] || { echo "✗ no token or tls.crt in $dir (run llm-bridge once)" >&2; exit 1; }
cert=$(mktemp)
trap 'rm -f "$cert"' EXIT
kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key \
  -o jsonpath='{.items[0].data.tls\.crt}' | base64 -d > "$cert"
# The file ends in a newline; the header value must not.
want=$( { tr -d '\n' < "$dir/token"; cat "$dir/tls.crt"; } | shasum -a 256 | cut -d' ' -f1)
kubectl create secret generic maar-secret -n maar \
  --from-file=MAAR_AI_BRIDGE_TOKEN=<(tr -d '\n' < "$dir/token") --from-file=MAAR_AI_BRIDGE_CERT="$dir/tls.crt" \
  --dry-run=client -o yaml \
  | kubeseal --cert "$cert" --format yaml --merge-into "$here/sealed-secret.yaml"
kubectl apply -f "$here/sealed-secret.yaml" >/dev/null
# The controller unseals asynchronously: wait (bounded) until both new values are in the Secret.
live() {
  (kubectl -n maar get secret maar-secret -o jsonpath="{.data.$1}" 2>/dev/null || true) | base64 -d 2>/dev/null
}
for _ in $(seq 1 30); do
  have=$( { live MAAR_AI_BRIDGE_TOKEN; live MAAR_AI_BRIDGE_CERT; } | shasum -a 256 | cut -d' ' -f1) || have=""
  if [[ "$have" == "$want" ]]; then
    echo "✓ MAAR_AI_BRIDGE_TOKEN and MAAR_AI_BRIDGE_CERT are in maar-secret"
    exit 0
  fi
  sleep 1
done
echo "✗ maar-secret does not hold the new bridge token and certificate after 30s (check the sealed-secrets controller)" >&2
exit 1
