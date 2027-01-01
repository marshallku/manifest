#!/usr/bin/env bash
# Merge the config and the named keys of ~/.config/dash/tokens.env into sealed-secret.yaml.
# The other keys stay sealed as they are, and no value is printed or passed as an argument.
# LLM_BRIDGE_TOKEN and LLM_BRIDGE_CERT come from llm-bridge's own files instead.
#   bash kubernetes/service/dash/reseal.sh DASH_PIN_DAD GOOGLE_REFRESH_TOKEN
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
dir="${DASH_PRIVATE:-$HOME/.config/dash}"
bridge="${LLM_BRIDGE_CONFIG:-$HOME/.config/llm-bridge}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

files=(--from-file=DASH_CONFIG_YAML="$dir/family.yaml")
for key in "$@"; do
  case "$key" in
    LLM_BRIDGE_TOKEN) source="$bridge/token" ;;
    LLM_BRIDGE_CERT) source="$bridge/tls.crt" ;;
    *) source="" ;;
  esac
  if [[ -n "$source" ]]; then
    [[ -s "$source" ]] || { echo "✗ $source is missing or empty (run llm-bridge once)" >&2; exit 1; }
    # The token goes into a header, which cannot hold the file's final newline.
    if [[ "$key" == LLM_BRIDGE_TOKEN ]]; then tr -d '\n' < "$source" > "$work/$key"; else cp "$source" "$work/$key"; fi
    files+=(--from-file="$key=$work/$key")
    continue
  fi
  # A missing line would otherwise be sealed as an empty value.
  [[ "$(grep -cE "^$key=.+" "$dir/tokens.env")" == 1 ]] || { echo "✗ $key needs exactly one line with a value" >&2; exit 1; }
  if [[ "$key" == DASH_PIN_DAD ]] && ! grep -qE "^$key=[0-9]{4,12}$" "$dir/tokens.env"; then
    echo "✗ $key is not 4 to 12 digits; dash would not start" >&2
    exit 1
  fi
  sed -n "s/^$key=//p" "$dir/tokens.env" | tr -d '\n' > "$work/$key"
  files+=(--from-file="$key=$work/$key")
done

kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key \
  --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].data.tls\.crt}' | base64 -d > "$work/cert"
kubectl create secret generic dash-secret -n dash "${files[@]}" --dry-run=client -o yaml \
  | kubeseal --cert "$work/cert" --format yaml --merge-into "$here/sealed-secret.yaml"
echo "✓ sealed DASH_CONFIG_YAML $*"
