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

The other keys are the `${...}` references inside that config: `STATUS_TOKEN`,
`INFLUX_TOKEN`, `HA_TOKEN`, `PUSH_N8N_TOKEN` and one `DASH_TOKEN_*` per person.
The ones dash itself issues are kept in `~/.config/dash/tokens.env` on the
author's machine. dash refuses to start if one is missing rather than sending a blank
credential and collecting a 401.

## Resealing

Editing the config means resealing the whole secret — there is no partial
update. Working copy: `~/dev/dash/dash.v2.yaml` (gitignored there).

```sh
cert=$(mktemp)
kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key \
  -o jsonpath='{.items[0].data.tls\.crt}' | base64 -d > "$cert"

kubectl create secret generic dash-secret -n dash \
  --from-file=DASH_CONFIG_YAML="$HOME/dev/dash/dash.v2.yaml" \
  --from-literal=STATUS_TOKEN=... \
  --from-literal=INFLUX_TOKEN=... \
  $(sed 's/^/--from-literal=/' "$HOME/.config/dash/tokens.env") \
  --dry-run=client -o yaml \
  | kubeseal --cert "$cert" --format yaml > kubernetes/service/dash/sealed-secret.yaml
```

Then commit, `kubectl apply -f`, and restart the deployment — the config is read
once at startup:

```sh
kubectl -n dash rollout restart deployment/dash-web
```

## Data volume

`pv-pvc.yaml` holds the SQLite file. The image runs as uid 65532 and hostPath
volumes ignore `fsGroup`, so create the directory on k3s01 first:

```sh
sudo install -d -o 65532 -g 65532 -m 0750 /var/lib/k3s-data/dash
```

## Home Assistant token

`HA_TOKEN` is a long-lived token of a dedicated **non-admin** Home Assistant
user. Until it exists, `tokens.env` holds a placeholder and `dash.v2.yaml` points
the `home` source at a closed loopback port, so that dash does not trip Home
Assistant's failed-login alerts. To connect it, put the token in `tokens.env`,
set the real `url` (noted beside it) in `dash.v2.yaml`, and reseal.

## Rolling back to v1

v1 reads a different config. Restore the previous `sealed-secret.yaml` and
`values.yaml`, and pin the image to `ghcr.io/marshallku/dash:2`, the last v1
build, instead of `:latest`.

## ghcr-secret

Cloned from an existing namespace rather than minting a new token, so there is
one GHCR credential in the homelab and not four. If it is ever rotated, every
namespace holding a copy has to be resealed.
