# Decision record: Hermes PR reviewer on Kubernetes

How it works: [architecture.md](architecture.md). Real output: [walkthrough.md](walkthrough.md). Versions: [versions.md](../versions.md).

## Diagram

```
 you --127.0.0.1:18080--> Envoy Gateway --> kagent 0.10.7 controller (+UI, Postgres)
   --> relay pod (agent hermes-review; A2A 0.3 -> 1.0; no API token)
   --> Sandbox hermes-r (gVisor, uid 10000, no SA token, PVC /opt/data)
        Hermes + pr-review plugin --> LiteLLM "reviewer" --> model server (Ollama via host relay)
                                  --> pr-bridge (only GitHub writer, COMMENT only) --> api.github.com
 Flux <-- this repo: crds -> infra + secrets -> apps -> policies; entry after infra
```

## Choices
- **Hermes owns the workflow** (pr-review plugin: collect -> review -> publish, journal on the PVC). pr-bridge only polls, holds the token and posts.
- **Every open PR is reviewed** except label `no-check`; drafts wait until ready; one review per commit (hidden marker, a POST is never retried).
- **kagent 0.10.7.** 1.0.2 and 1.1.0 bundle a gVisor whose systrap platform runs out of memory on WSL and expose no platform setting.
- **Relay pod:** kagent cannot point an agent at an existing Service; running Hermes as kagent's own Deployment would lose the sandbox, gVisor and the PVC.
- **Isolation:** agent-sandbox + gVisor, default-deny in every app namespace, one entry port on 127.0.0.1, workloads non-root without unneeded API tokens.
- **One GitHub token per job** (pr-bridge, sample PRs, push). The pr-bridge token cannot push.
- **Secrets:** SOPS + age, decrypted by Flux's kustomize-controller.
- **Rollout = `restart-hermes.sh`** after Flux applies a Git change: agent-sandbox does not replace a running pod on a template change. The PVC keeps memory, conversations and runs.
- **Trigger: polling every 60 s**, no public webhook endpoint needed.
- **Model via LiteLLM**, one alias `reviewer`: a provider switch is one file.

## Rejected
- Hermes as kagent's own Deployment (loses sandbox, gVisor, PVC). A GitHub skill inside Hermes (Hermes would hold the token and need the internet).
- A bridge-driven workflow (Hermes as a stateless function). A shared A2A bearer token. Sealed Secrets / External Secrets. Docker Desktop.

## Did not work the first time
- **kagent UI and controller restart loops.** Not crashes: the UI startup probe allowed about 3 s; the controller exited when Postgres DNS was not ready yet. Fix: a longer UI startup budget and an init container that waits for Postgres. Result: no restarts across a cold node start.
- **kagent 1.x on WSL:** gVisor systrap out of memory. Stayed on 0.10.7 with a relay.
- **pr-bridge retried `POST /reviews`** after a timeout and left three reviews. It now never retries a POST and re-checks with GETs.

## Limits
- **One node, local-path PVs:** rescheduling is shown with cordon + drain on that node; with several nodes the pod could only return to the same node.
- **LiteLLM runs without a database**, so Hermes uses the master key (virtual keys need a database). Only Hermes can reach LiteLLM.
- **Memory:** the memory store on the PVC survives every disruption; the agent does not write memory over A2A, by design (it only gets the pr_review tools).
- **kagent:** auth mode `unsecure` (UI and API on 127.0.0.1 only); the chart's ClusterRoles are kept; controller egress to the kind network on :6443.
- Reviews post as the token owner, not a bot. The first A2A reply right after a restart can be empty (one retry answers).
- The OpenRouter path is an example config, not exercised end to end.

## Next
GitHub App instead of a personal token · webhook front with polling as backstop · LiteLLM with a database and per-client keys · network storage · kagent 1.x once its gVisor platform is configurable, then drop the relay · `trusted-proxy` auth · server-side apply for `sops-age`.
