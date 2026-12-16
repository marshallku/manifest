# oncall-game — namespace secrets

The workload is a factory app ([`../../apps/oncall-game/values.yaml`](../../apps/oncall-game/values.yaml)).
Its namespace needs one secret, sealed and applied by hand once — the factory ApplicationSet only watches
`kubernetes/apps/*`.

```sh
kubectl create namespace oncall-game
kubectl apply -f kubernetes/service/oncall-game/
```

| Secret | Why |
| --- | --- |
| `ghcr-secret` | `ghcr.io/marshallku/oncall-game` is a private package; cloned from `dash` |
