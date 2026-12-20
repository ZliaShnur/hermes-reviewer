# Pinned versions

Everything the build installs or runs is pinned here. Images are never pulled from the internet at reconcile
time: third-party images use tag + `imagePullPolicy: IfNotPresent` with the digest recorded in
`bootstrap/images.lock` and checked on the node.

## From the design (`docs/specs/2026-12-20-hermes-k8s-design.md`)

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

Exact digests and sha256 sums of everything fetched are in `bootstrap/images.lock`, `bootstrap/charts.lock` and
`bootstrap/tools.lock`.
