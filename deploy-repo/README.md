# cert-manager (Kustomize + Argo CD)

```
deploy-repo/
├── cert-manager/                     # 1. installs cert-manager itself
│   ├── base/
│   │   ├── kustomization.yaml
│   │   └── cert-manager.yaml         # vendored upstream v1.21.1 (do not edit)
│   └── overlays/
│       ├── dev/   kustomization.yaml + resources-patch.yaml
│       └── prod/  kustomization.yaml + resources-patch.yaml
├── cert-manager-config/              # 2. issuer + certificates
│   ├── base/
│   │   ├── kustomization.yaml
│   │   ├── cluster-issuer.yaml       # signs with your root CA
│   │   ├── certificate-nifi.yaml     # NiFi server/client cert + PKCS12 keystores
│   │   └── certificate-prometheus-client.yaml
│   └── overlays/
│       ├── dev/   CA + keystore password generated from git (non-prod only)
│       └── prod/  secrets created out-of-band
└── argocd/                           # Argo CD Applications
    ├── cert-manager-dev.yaml
    ├── cert-manager-config-dev.yaml
    ├── cert-manager-prod.yaml
    └── cert-manager-config-prod.yaml
```

## Before first use

1. DevOps mirrors the three images to the internal registry:
   - `quay.io/jetstack/cert-manager-controller:v1.21.1`
   - `quay.io/jetstack/cert-manager-webhook:v1.21.1`
   - `quay.io/jetstack/cert-manager-cainjector:v1.21.1`
2. Replace placeholders:
   - `<your-registry>` in `cert-manager/overlays/*/kustomization.yaml`
   - `<your-repo-url>` in `argocd/*.yaml`
   - Namespaces `nifi` / `monitoring` and DNS names in `cert-manager-config/`
3. Root CA:
   - **dev**: put `tls.crt` / `tls.key` in `cert-manager-config/overlays/dev/ca/`
   - **prod**: create secrets manually (see comments in `overlays/prod/kustomization.yaml`)

## Deploy order

```bash
kubectl apply -f argocd/cert-manager-dev.yaml          # wait until Healthy
kubectl apply -f argocd/cert-manager-config-dev.yaml
```

## Validate locally

```bash
kustomize build cert-manager/overlays/dev
kustomize build cert-manager-config/overlays/dev
```

## Verify in cluster

```bash
kubectl -n cert-manager get pods
kubectl get clusterissuer root-ca-issuer          # READY=True
kubectl -n nifi get certificate nifi-tls          # READY=True
kubectl -n nifi get secret nifi-tls -o jsonpath='{.data}' | jq 'keys'
# -> ca.crt, keystore.p12, tls.crt, tls.key, truststore.p12
```

## Wiring into NiFi (in the NiFi deployment, not this repo)

Mount the secret as a volume (no `subPath`, so renewals propagate):

```yaml
volumes:
  - name: nifi-tls
    secret:
      secretName: nifi-tls
containers:
  - name: nifi
    volumeMounts:
      - name: nifi-tls
        mountPath: /opt/nifi/certs
        readOnly: true
```

`nifi.properties`:

```properties
nifi.security.keystore=/opt/nifi/certs/keystore.p12
nifi.security.keystoreType=PKCS12
nifi.security.keystorePasswd=<from nifi-keystore-pass>
nifi.security.keyPasswd=<from nifi-keystore-pass>
nifi.security.truststore=/opt/nifi/certs/truststore.p12
nifi.security.truststoreType=PKCS12
nifi.security.truststorePasswd=<from nifi-keystore-pass>
nifi.security.autoreload.enabled=true
nifi.security.autoreload.interval=10 secs
```

## Upgrading cert-manager

Replace `cert-manager/base/cert-manager.yaml` with the new release manifest,
bump `newTag` in the overlays, mirror the new images, commit.
