# Decision record: Hermes PR reviewer on Kubernetes

What was built, why, what broke on the way, and what is left. Full design: [docs/design.md](design.md).
Real output: [docs/walkthrough.md](walkthrough.md). Pinned versions: [versions.md](../versions.md).

## Diagram

As built (design section 5.1, adjusted: no smee, Envoy Gateway entry as deployed):

```
 You (127.0.0.1 only)
        |  http://127.0.0.1:18080  (kind extraPortMapping -> NodePort 30080)
        v
 [envoy-gateway-system] Envoy Gateway (chart v1.10.1) -- routes only: kagent UI, kagent A2A (/api/a2a/...)
        v
 [kagent] kagent controller :8083 (0.10.7) + UI + Postgres
        |  A2A 0.3 message/send -> http://hermes-review.kagent:8080/
        v
 [kagent] relay pod (BYO Agent "hermes-review", runc, hardened)
        |  A2A 1.0 SendMessage + Bearer <peer token "kagent-relay">
        v
 [hermes-review] Sandbox hermes-r (gVisor ptrace, uid 10000, no SA token, PVC /opt/data)
        |  Hermes gateway + pr-review plugin (collect, save_review, publish, list_runs)
        |-- model calls --> [llm-gateway] LiteLLM :4000, alias "reviewer" --> Ollama (host relay :11435)
        '-- /collect, /publish --> [review] pr-bridge :8080 (PAT holder, no LLM)
                                        |--> api.github.com :443 (polls open PRs every 60 s)
                                        '--> kagent controller :8083 (sends tasks)
 Flux (flux-system) <-- GitHub fork of hermes-reviewer: crds -> infra -> secrets -> apps -> policies -> entry
```

## Choices

- **kagent 0.10.7, not 1.0.2.** 1.0.2 (Substrate) never got an Agent Ready on WSL (`GoldenActorCrashed`,
  gVisor systrap out of memory). 0.10.7: Agent Ready in 16 s. Move to 1.x when Substrate exposes a gVisor
  platform setting; the relay then goes, Hermes is unchanged.
- **Stay on 0.10.7 after re-testing v1.1.0 (22 Dec, 1-hour timebox, A2A 1.0 evaluated early).** v1.1.0's bundled
  gVisor (20261207.3) fails with systrap on the WSL kernel ("creating process: out of memory"); ptrace works, but
  neither SandboxConfig nor atelet has a platform or runsc-flag setting. The one fix (a repacked runsc asset forcing
  ptrace) did not fit the hour, so no v1.1.0 agent answered a v1 `SendMessage`. We keep A2A 0.3 paths and the relay.
- **Relay pod.** No kagent version can point a BYO Agent at an existing Service. Running Hermes as the BYO
  Deployment would lose agent-sandbox, gVisor and the PVC. The relay also translates A2A 0.3 to 1.0.
- **Hermes owns the workflow** through the `pr-review` plugin (collect, review, publish, journal on the PVC).
  pr-bridge is only trigger + token holder and the only GitHub writer (event forced to COMMENT, marker escaped).
- **gVisor platform ptrace.** systrap fails on the WSL kernel. Same isolation model, slower syscalls.
- **Hermes hardening variant B:** non-root uid/gid 10000, seccomp RuntimeDefault, no SA token, memory emptyDir
  at `/run` for s6.
- **Least privilege, 22 Dec:** the relay runs under its own SA `hermes-review-relay` with no API token; kagent-ui
  and kagent-postgresql mount no SA token (Flux postRenderers); agent-sandbox-controller runs non-root 65532,
  read-only rootfs, drop ALL, seccomp RuntimeDefault. LiteLLM runs as uid 1000; Hermes has APE false + drop ALL.
- **Durability, 22 Dec (verify `--stage 8`, `scripts/check-durability.sh`):** all state is on the PVC. Three
  disruptions, each followed by the same checks: D1 pod delete mid-run, D2 rollout from a Git change, D3 cordon +
  drain + uncordon. After each: new pod UID, same PVC UID, run history (journal + `list_runs` via kagent), the same
  A2A contextId recalls a label given before, memory store sha256 unchanged. Rollout = `scripts/restart-hermes.sh`:
  the agent-sandbox controller does not replace a running pod on a podTemplate change. Memory proof = the memory
  STORE survives every disruption; the agent does not write memory over A2A, by design (least privilege:
  A2A sessions get only `pr_review` + `no_mcp`). G6: an `e2e/` PR got exactly one COMMENT review per commit, untouched.
- **A2A auth by named peer** (`kagent-relay`), not a shared bearer token.
- **LiteLLM in cluster**, one alias `reviewer`: a provider switch is one Git change.
- **Trigger: polling every 60 s.** smee was the plan; it was cut.
- **Secrets: SOPS + age**; the age key goes into `flux-system/sops-age`, kustomize-controller decrypts.
- **Entry: Envoy Gateway**, one port on 127.0.0.1. Got Ready on attempt 2 of its timebox.
- **Cluster: kind + kindnet**, which enforces NetworkPolicy on gVisor pods.
- **GitHub: three fine-grained PATs** on the fork: pr-bridge (Pull requests RW, Contents R, Metadata R; its write
  probe returns 403), sample-PR (Contents RW, Pull requests RW), push (Contents RW). Only pr-bridge holds one in the cluster.
- **Shipping: `bootstrap.sh`** on Linux/WSL with Docker; artifacts prefetched by the resumable `prefetch.sh`.

## Rejected

- kagent 1.0.2 with Substrate (above). Hermes as the BYO Deployment (loses sandbox, gVisor, PVC).
- Bridge-driven workflow (Hermes becomes a stateless function). Hermes-native GitHub skill (Hermes would hold
  the token, need internet and a terminal).
- runc + hardened securityContext for Hermes (fallback only). Hermes as root (variant A); no s6 (variant C, fallback).
- Shared A2A bearer token (caller "not trusted"). Hermes calling Ollama directly (provider change edits Hermes).
- cloudflared (random URL), ngrok (account), `gh webhook forward` (testing only) as webhook front.
- Sealed Secrets (key backup), External Secrets (needs a store).
- Docker Desktop (dedicated `hermes-lab` WSL distro with Docker Engine instead).

## Did not work first time

- gVisor systrap on WSL: out of memory. Fixed with platform ptrace.
- kagent 1.0.2 / Substrate: `GoldenActorCrashed`. Fixed by moving to 0.10.7 + relay.
- Slow image pulls: 10 failures in 7.5 h. Fixed with the resumable fetcher (`prefetch.sh`) and local loads.
- Spike checks: wrong review-comments endpoint, `/v1/models` checked before routing, journal read too early.
- Kind node stopped after a WSL VM restart. `bootstrap.sh` (and every script, via `hr_up`) now starts it.
- Bootstrap `wait` counted `clusters/local/kustomization.yaml` as a Kustomization. Fixed.
- pr-bridge retried `POST /reviews` and left 3 marker reviews; it now re-checks with GETs only. Python base
  image not prefetched; `HEAD_PREFIX` empty. All fixed.
- The smoke check passed on an empty reply. It now requires text from Hermes.
- Envoy attempt 1: the HelmRelease asked for chart `gateway-helm:1.10.1`; the local registry has `v1.10.1`.
  Fixed in attempt 2.
- `check-entry.sh` hit a cold-start race (http 000). A bounded wait was added.
- kagent-ui restarted ~4 times per node start: the chart's startupProbe allowed ~3 s (period 1, threshold 3),
  less than a cold start. Fixed with `ui.startupProbe` period 2 s x 30 (60 s budget) in the HelmRelease values.
- kagent-controller restarted ~3 times per node start: its first DB migration exits when
  `kagent-postgresql.kagent.svc` does not resolve yet. Fixed with a Flux postRenderers init container
  (`pg_isready`, bounded 90 x 2 s, non-root). Proof: 0 new restarts over 30 min; after a cold node start only the
  node-stop restart, all pods Ready at t+71 s, check-entry 5/0.
- Durability check, 3 check bugs (not product failures): bridge threads interleave JSON log lines, so the check
  missed `task_sent` (now extracts each event object first); the model refused to store a "code word" (now a
  "public reference label"); the first A2A reply right after `restart-hermes.sh` was empty (now one retry after 20 s).
- The build itself stalled 09:51-14:46 on 21 Dec: chat-started turns lost device access. Moved to a schedule
  that does one bounded step per run.

## Limits

- No WSL image release. No smee (polling only). No `render_diff`. Plain-Linux bootstrap untested.
- OpenRouter path untested; small (non-27B) model untested. We ran `qwen3.8:27b` on Ollama.
- kagent `SandboxAgent` not examined. Single node, local-path PVs: rescheduling was proven as cordon + drain +
  uncordon on that one node. A local-path PV is node-bound, so on several nodes the pod could only return to the
  same node; production needs storage that can follow the pod.
- The first A2A reply right after `restart-hermes.sh` can be empty ("no reply text from Hermes"); a second ask
  20 s later answers. The durability check retries once.
- Reviews post as the repo owner (the PATs belong to the owner's account), not as a separate bot identity.
- age X25519 keys are not post-quantum. The sops-age key also sits in the last-applied annotation.
- kagent `auth.mode: unsecure`; the UI route fronts the kagent API without auth (127.0.0.1 only). 0.10.7 offers
  only `trusted-proxy`, which needs oauth2-proxy and an OIDC provider.
- Relay runs on runc.
- Hermes holds the LiteLLM master key: LiteLLM runs stateless (no DB), so virtual keys are not available. Only
  Hermes can reach :4000 (NetworkPolicy, proven by check-network allow + deny) and there is one model route.
- pr-bridge `task_sent` log line is unreliable (journal + review are the proof). SIGKILL leaves a `/dev/shm`
  header file.
- Node-restart fail-open test was cut. Controller egress to 172.30.0.0/16:6443 is broad: the kind control-plane IP
  (172.30.0.2 today) is not guaranteed to stay the same after a rebuild, so it was not narrowed to /32.
- kagent-controller keeps the chart's cluster-wide ClusterRoles (0.10.7 chart; a namespaced mode was not examined).
- pr-bridge `/publish` does not apply the skip rule (`no-check`, draft): the agent could publish on a skipped PR.
  The bridge never sends a task for one.
- Agent card path is `agent-card.json` (A2A 0.3).
- `teardown.sh` was run only with `--dry-run`.

## Next

- A bot account or a GitHub App, so reviews post under their own identity.
- smee (or another) webhook front, polling kept as backstop.
- kagent 1.x once Substrate exposes the gVisor platform; drop the relay. Other routes: a non-WSL Linux node
  (systrap works), a supported custom SandboxConfig with a ptrace runsc asset, or the microvm class (WSL has KVM).
  Keep the UI startupProbe fix (1.1.0 still ships the 3 s probe); the controller DB wait comes upstream (#3805).
- LiteLLM with its own Postgres and a per-client virtual key with a budget, instead of the master key in Hermes.
- One shared skip rule in pr-bridge `/publish`. Controller egress to the API server /32, with a check that the
  `kubernetes` EndpointSlice IP equals the policy IP. kagent `trusted-proxy` auth with oauth2-proxy + OIDC.
- Network storage instead of local-path PVs.
- Calico or Cilium only if the restart fail-open reproduces.
- Post-quantum age keys; server-side apply for `flux-system/sops-age`.
