# blog-admin — namespace prerequisites

Applied by hand before (or right after) the factory app syncs; ArgoCD does not deliver these.

```sh
kubectl create namespace blog-admin --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f kubernetes/service/blog-admin/sealed-ghcr-secret.yaml
```

## ghcr-secret

Cloned from `dash` like the other factory namespaces (one GHCR credential in the homelab):

```sh
cert=$(mktemp)
kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key \
  -o jsonpath='{.items[0].data.tls\.crt}' | base64 -d > "$cert"
kubectl -n dash get secret ghcr-secret -o json \
  | jq '{apiVersion, kind, type, data, metadata: {name: "ghcr-secret", namespace: "blog-admin"}}' \
  | kubeseal --cert "$cert" --format yaml > kubernetes/service/blog-admin/sealed-ghcr-secret.yaml
```

The app holds no other secret: the operator signs in with the blog's Root account and the backend
token lives only in the browser's HttpOnly cookie.
