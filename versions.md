# Pinned versions

Everything the build installs or runs is pinned here. Images are never pulled from the internet at reconcile
time: third-party images use tag + `imagePullPolicy: IfNotPresent` with the digest recorded in
`bootstrap/images.lock` and checked on the node.

## From the design ([docs/design.md](docs/design.md))

| Component | Version / reference | Digest / note |
|---|---|---|
| kind | v0.33.0 | |
| kind node | `kindest/node:v1.37.0` | `sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5` |
| gVisor | `release-20261214.0` | platform `ptrace` (setting `GVISOR_PLATFORM`, default ptrace) |
| agent-sandbox | v1.0.15 | API `agents.x-k8s.io/v1beta1` |
| kagent charts | `kagent-crds` 0.10.7, `kagent` 0.10.7 | |
| kagent controller | `ghcr.io/kagent-dev/kagent/controller:0.10.7` | `sha256:5a96e98c4a86baa34490378b5feee5f22d22ac20ad615678711b2a30eb240860` |
| kagent UI | `ghcr.io/kagent-dev/kagent/ui:0.10.7` | `sha256:34f2119254a25a92b4e9431d6579443155ad595acf678bd1a58955f3084d93a6` |
| PostgreSQL | `postgres:18.6-alpine3.23` | `sha256:f1031bf693d8d60b0a0380c51a3510607c7a93c7c1d18bf7af94a3a8dbeb40b8` |
| LiteLLM | `ghcr.io/berriai/litellm:v1.108.33` | index `sha256:3cb4df70b7ef8029c6b8cbf7421b11b96e4eee9636bb8e49bdf47f4737eef35c`, amd64 `sha256:a9c487ffaaa8f941fde76ddedb7535e258a1b9468190e8fdecf1127e39c455c2` |
| Hermes | `nousresearch/hermes-agent:stable` linux/amd64 | `sha256:b0e5bdb038494622edd69233e3878742acd71a76627f5af0539528a54511b650`; local tag `docker.io/nousresearch/hermes-agent:pinned-b0e5bdb03849`, `imagePullPolicy: Never` |
| relay / pr-bridge base | `python:3.13-alpine` | `sha256:2dafa4c95926379dcc636436837cce19e084c7c42cf65f141e011529febca06e`; built as `localhost/hermes-relay:<src12>`, `localhost/pr-bridge:<src12>`, `imagePullPolicy: Never` |
| Model | `qwen3.8:27b` (Ollama on the host) | reached via relay `172.30.0.1:11435` |

## Newly pinned (checked 20 Dec 2026)

| Component | Version | Released | Source / note |
|---|---|---|---|
| Flux | v2.10.2 | 10 Dec 2026 | github.com/fluxcd/flux2/releases. source-controller v1.10.3, kustomize-controller v1.10.3, helm-controller v1.7.3; only these three controllers (no notification-controller). |
| SOPS | v3.13.3 | 23 Jul 2026 (latest) | github.com/getsops/sops/releases |
| age | v1.3.2 | 29 Aug 2026 | github.com/FiloSottile/age/releases. v1.4.0 (1 Dec 2026) makes post-quantum keys the default; SOPS 3.13.3 / kustomize-controller v1.10.3 support for those keys is unverified, so 1.3.2 with an X25519 key. "Move to PQ keys" is listed under next steps. |
| Envoy Gateway | v1.10.1 | 9 Dec 2026 | chart `oci://docker.io/envoyproxy/gateway-helm` v1.10.1, bundled Gateway API v1.6.1, Envoy Proxy distroless v1.40.x (exact tag from the chart values). Supports Kubernetes 1.34-1.37. Sources: gateway.envoyproxy.io/news/releases/matrix and /notes/v1.10.1. |
| Registry | `docker.io/library/registry:3` | | digest recorded at fetch time (`bootstrap/images.lock`) |
| helm | v3.19.0 | | push only; sha256 recorded at fetch time (`bootstrap/tools.lock`) |

## Recorded at fetch time (20 Dec 2026, `scripts/prefetch.sh`)

| Artifact | Reference | Digest / sha256 |
|---|---|---|
| Flux controllers (from `flux install --export --version=v2.10.2`) | `ghcr.io/fluxcd/source-controller:v1.10.3` | `sha256:bd319b86a104e1e9ead3b72031f6c34effb667d05392e5ac6dda2b3ada53637d` |
| | `ghcr.io/fluxcd/kustomize-controller:v1.10.3` | `sha256:1602681c9415de22d3dd9164b9e12713716e82856e1010c383b5f6dd3d5ccf4d` |
| | `ghcr.io/fluxcd/helm-controller:v1.7.3` | `sha256:c242ddc0cc273b3c9c40081e67245c5f3e943f24276792938a3185418f9d4ebd` |
| agent-sandbox controller | `registry.k8s.io/agent-sandbox/agent-sandbox-controller:v1.0.15` | `sha256:31481ec7aaa0f41dfa051be08dd1229c33b2e81eb2c5cc6229ede91bd1f3a6f0` |
| agent-sandbox manifest | v1.0.15 `sandbox-with-extensions.yaml` | `sha256:96f2fdcbb84597aebf74dfeff190cb14e1c73ac249f52f01e13d64e99c7ca360`. The release has no `manifest.yaml` asset, so the core manifest is `sandbox-with-extensions.yaml`. Vendored unchanged as `infrastructure/controllers/agent-sandbox/sandbox-with-extensions-v1.0.15.yaml` (same sha256); it creates namespace `agent-sandbox-system`. Its controller image ref equals the `images.lock` ref; a kustomize patch sets `imagePullPolicy: IfNotPresent`. |
| Registry | `docker.io/library/registry:3` | `sha256:5899cc96578f6bebce9d7cf8a910ced5f15b42ca5914544d2552ba8e89cfb92a` (amd64 manifest `sha256:d0fc43ca211844e3b8a41aed0c6c5c98306d4766d550d105e75b76b4a3a7c684`) |
| helm | v3.19.0 `helm-v3.19.0-linux-amd64.tar.gz` | `sha256:a7f81ce08007091b86d8bd696eb4d86b8d0f2e1b9f6c714be62f82f96a594496` (matches get.helm.sh .sha256sum) |
| flux CLI | v2.10.2 `flux_2.10.2_linux_amd64.tar.gz` | `sha256:bb8d4e122bbd22224ecbbd519e0ef65d74e2468410f4293ad56926d1db769544` (matches the release checksums) |
| sops | v3.13.3 `sops-v3.13.3.linux.amd64` | `sha256:e5bec3346a873ae91d871550f3e698c1aad962aff462a080e40f25fde17fef6b` (matches the release checksums) |
| age | v1.3.2 `age-v1.3.2-linux-amd64.tar.gz` | `sha256:cbe24006683f8eb669266162894b9a522a1af52f2665fbc63a4bb032ed26ac10` (no published checksum file) |
| Envoy Gateway chart | `oci://docker.io/envoyproxy/gateway-helm` v1.10.1 | tgz `sha256:dfbd40989c21e3a75434e45c5bbf0ecd4cdf5a05443861eaa4f1d80782cc3148` (OCI manifest `sha256:5f9c690878489c3560d841a73a9d1228ed6616bbb4e40844aee9a853e0fdee9a`) |
| Envoy Gateway | `docker.io/envoyproxy/gateway:v1.10.1` | `sha256:2a44052a88f02ae07e693543b19f88a8b800e6487433b9ec63d3eefff05cf9fd` |
| Envoy Proxy | `docker.io/envoyproxy/envoy:distroless-v1.40.2` | `sha256:09ca6f2140a61ad8df11779a4a30d52b48433d444466328494f9188c9c35eded`. The chart values leave `global.images.envoyProxy.image` empty (default built into the control plane), so the tag is the default compiled into the gateway v1.10.1 binary. |

Exact digests and sha256 sums of everything fetched are in `bootstrap/images.lock`, `bootstrap/charts.lock` and
`bootstrap/tools.lock`.

## As built (final, 21 Dec 2026)

| Component | Used | Note |
|---|---|---|
| Envoy Gateway HelmRelease | chart `gateway-helm` version `v1.10.1` from `oci://172.30.255.250:5000/charts` | the local registry holds the tag with the `v` prefix; `1.10.1` without it was not found (fixed in Envoy attempt 2) |
| Model | `qwen3.8:27b` on 2x RTX 3090, host Ollama | OpenRouter config present but NOT TESTED |
| gVisor platform | `ptrace` | `systrap` fails on WSL2 |
