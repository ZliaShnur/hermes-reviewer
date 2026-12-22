# Decision record: Hermes PR reviewer on Kubernetes

One page. Detail (every limit, every first-time failure): [design.md section 15](design.md#15-limits-and-history-detail).
Design: [design.md](design.md). Real output: [walkthrough.md](walkthrough.md). Versions: [versions.md](../versions.md).

## Diagram

```
 you --127.0.0.1:18080--> Envoy Gateway --> kagent 0.10.7 controller :8083 (+UI, Postgres)
   --> relay pod (A2A 0.3 -> 1.0, own SA, no API token)
   --> Sandbox hermes-r (gVisor ptrace, uid 10000, no SA token, PVC /opt/data)
        Hermes + pr-review plugin --> LiteLLM :4000 "reviewer" --> local model (Ollama via host relay)
                                  --> pr-bridge :8080 (only GitHub writer, COMMENT only) --> api.github.com
 Flux <-- this repo: crds -> infra + secrets -> apps -> policies; entry after infra
```

## Choices
- **Hermes owns the workflow** (pr-review plugin: collect -> review -> publish, journal on the PVC). pr-bridge only polls, holds the token and posts.
- **Reviews every open PR** except label `no-check`; drafts wait until "ready for review"; one review per commit (hidden marker, POST never retried).
- **kagent 0.10.7.** 1.0.2 and v1.1.0 (re-tested 22 Dec, 1-hour timebox) bundle a gVisor whose systrap platform runs out of memory on WSL, with no platform setting. Upgrade path in Next.
- **Relay pod:** no kagent version points a BYO Agent at an existing Service; Hermes as the BYO Deployment would lose sandbox, gVisor and PVC.
- **Isolation:** agent-sandbox + gVisor (ptrace), default-deny in every app namespace, one entry port on 127.0.0.1. Workloads non-root, no unneeded SA tokens.
- **Three GitHub tokens**, one per job (bridge: PR RW / Contents R; sample PR: Contents + PR RW; push: Contents RW). The bridge token cannot push (write probe 403).
- **Secrets:** SOPS + age, decrypted by Flux's kustomize-controller.
- **Rollout = `restart-hermes.sh`** after Flux applies a Git change: agent-sandbox does not replace a pod on a template change. The PVC keeps memory, conversations and runs (pod delete, Git rollout, cordon + drain all proven).
- **Trigger: polling every 60 s.** Webhook front (smee) cut for time.
- **Model via LiteLLM**, one alias `reviewer`: a provider switch is one Git change.

## Rejected
- Hermes as kagent's BYO Deployment (loses sandbox, gVisor, PVC). Hermes-native GitHub skill (Hermes would hold the token and need the internet).
- Bridge-driven workflow (Hermes as a stateless function). Shared A2A bearer token. Sealed/External Secrets. Docker Desktop.

## Did not work first time
- **kagent-ui and controller restart loops.** Not crashes: the UI startup probe allowed ~3 s; the controller exited when Postgres DNS was not ready. Fix: UI probe 2 s x 30, controller init container `pg_isready`. Proof: 0 restarts in 30 min and across a cold node start, check-entry 5/0.
- kagent 1.0.2 / v1.1.0: gVisor systrap out of memory on WSL. Stayed on 0.10.7 + relay.
- pr-bridge retried `POST /reviews` and left 3 reviews; it now never retries a POST and re-checks with GETs.
- The build stalled when chat turns lost device access; it moved to a schedule doing one bounded step per run.

## Limits
- **One node, local-path PVs:** rescheduling is proven with cordon + drain on that node; on more nodes the pod can only return to the same node.
- **LiteLLM runs without a database**, so Hermes holds the master key (no virtual keys). Only Hermes can reach :4000 (check-network allow + deny).
- **Memory:** the store on the PVC survives every disruption; the agent does not write memory over A2A, by design (only the pr_review toolset).
- **kagent:** `auth.mode: unsecure` (UI and API on 127.0.0.1 only; `trusted-proxy` needs oauth2-proxy + OIDC); chart ClusterRoles kept; controller egress to the kind /16 on :6443 (control-plane IP not stable across rebuilds).
- Reviews post as the repo owner (fine-grained PAT, not a bot). `/publish` does not re-apply the skip rule. The first A2A reply right after a restart can be empty (one retry answers).
- Tested with `qwen3.8:27b` on 2x RTX 3090. OpenRouter: not tested.
- Setup time on a clean machine: measured in the README rebuild, see README; plus the model download.

## Next
GitHub App instead of the owner PAT · webhook front with polling as backstop · LiteLLM with a DB and per-client virtual keys · network storage · kagent 1.x once Substrate exposes the gVisor platform (or a non-WSL node), then drop the relay · `trusted-proxy` auth · post-quantum age keys, server-side apply for `sops-age`.
