# dash — namespace secrets

The workload itself is a factory app ([`../../apps/dash/values.yaml`](../../apps/dash/values.yaml));
these are the two secrets its namespace needs before that will sync. Both are
sealed, so they are safe in this public repo, and both are applied by hand once
— the factory ApplicationSet only watches `kubernetes/apps/*`.

```sh
kubectl create namespace dash
kubectl apply -f kubernetes/service/dash/
```

| Secret | Why |
| --- | --- |
| `dash-secret` | `DASH_CONFIG_YAML` plus the credentials it references |
| `ghcr-secret` | `ghcr.io/marshallku/dash` is a private package |

## dash-secret

`DASH_CONFIG_YAML` is the **entire** `dash.yaml` as one key. dash reads its
config from that variable in preference to a file path, so there is no volume to
mount and the chart needed no change for it.

This is where the deployment's private half lives. The
[dash repo](https://github.com/marshallku/dash) is deliberately free of it — the
binary declares no hosts, ports or services — so this sealed blob and the
author's working copy are the only places the homelab's inventory exists.

The other keys are the `${...}` references inside that config, `INFLUX_TOKEN`,
`HA_TOKEN`, `PUSH_N8N_TOKEN`, one `DASH_TOKEN_*` per person and `DASH_PIN_DAD`, the
4 to 12 digits the owner types on a new device, plus
`DASH_SECRET_KEY` (64 hex digits), which seals the accounts the family connects
in the app. Keep that one: without it every connection has to be made again.
The ones dash itself issues are kept in `~/.config/dash/tokens.env` on the
author's machine. dash refuses to start if one is missing rather than sending a blank
credential and collecting a 401.

## Resealing

Working copy: `~/.config/dash/family.yaml`. To change only the config or the PIN,
merge those keys and leave the others sealed as they are:

```sh
set -o pipefail
cert=$(mktemp)
kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key \
  --sort-by=.metadata.creationTimestamp \
  -o jsonpath='{.items[-1:].data.tls\.crt}' | base64 -d > "$cert"

# Without this check a missing PIN would be sealed as an empty one.
[ "$(grep -cE '^DASH_PIN_DAD=[0-9]{4,12}$' "$HOME/.config/dash/tokens.env")" = 1 ] &&
kubectl create secret generic dash-secret -n dash \
  --from-file=DASH_CONFIG_YAML="$HOME/.config/dash/family.yaml" \
  --from-file=DASH_PIN_DAD=<(sed -n 's/^DASH_PIN_DAD=//p' "$HOME/.config/dash/tokens.env" | tr -d '\n') \
  --dry-run=client -o yaml \
  | kubeseal --cert "$cert" --format yaml \
      --merge-into kubernetes/service/dash/sealed-secret.yaml
```

To reseal every key:

```sh
cert=$(mktemp)
kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key \
  --sort-by=.metadata.creationTimestamp \
  -o jsonpath='{.items[-1:].data.tls\.crt}' | base64 -d > "$cert"

kubectl create secret generic dash-secret -n dash \
  --from-file=DASH_CONFIG_YAML="$HOME/.config/dash/family.yaml" \
  --from-literal=INFLUX_TOKEN=... \
  $(sed 's/^/--from-literal=/' "$HOME/.config/dash/tokens.env") \
  --dry-run=client -o yaml \
  | kubeseal --cert "$cert" --format yaml > kubernetes/service/dash/sealed-secret.yaml
```

Then commit, `kubectl apply -f`, and restart the deployment — the config is read
once at startup. A new `${...}` key also goes in `secretEnv` of the factory app's
`values.yaml`; then apply the secret before the commit, because Argo CD starts a
pod that needs the key as soon as it sees it:

```sh
kubectl -n dash rollout restart deployment/dash-web
```

## Data volume

`pv-pvc.yaml` holds the SQLite file and the map. The image runs as uid 65532 and hostPath
volumes ignore `fsGroup`, so create the directory on k3s01 first:

```sh
sudo install -d -o 65532 -g 65532 -m 0750 /var/lib/k3s-data/dash
```

## Home Assistant token

`HA_TOKEN` is a long-lived Home Assistant token. dash only calls the services
listed under the source's `allow`, but the token itself carries every right of
the user who made it, so prefer one made by a dedicated **non-admin** user. To
replace it, edit `tokens.env` and reseal.

## Map

`region.pmtiles` on the same volume is the map of the capital area, 36 MB, made as
`docs/MAP.md` in the dash repo says. Without it the screen uses words.

## Rolling back to v2

v2 kept its data in `dash.db`; this version writes `family.db` beside it and
never opens the old file. Restore the previous `sealed-secret.yaml` and
`values.yaml` and pin the image to `ghcr.io/marshallku/dash:4`, the last v2 build.

## ghcr-secret

Cloned from an existing namespace rather than minting a new token, so there is
one GHCR credential in the homelab and not four. If it is ever rotated, every
namespace holding a copy has to be resealed.
