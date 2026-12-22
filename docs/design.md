<!-- Copy of the design spec (2026-12-20). Private working-note paths were stripped by script;
     spike evidence is named as plain text (e.g. S05 [7] = spike 05-workflow results, stage 7). -->

# Hermes on Kubernetes: PR reviewer design

Status: draft for Boris's approval, 20 Dec 2026. Nothing in the real repo is built yet.
Sources: `*.png`, `2026-12-17-decisions.md` (Q-numbers below),
`2026-12-20-handoff.md`, `*.md`, Quick `kagent-0.10.md`,
`spike04b-authoring.md`, `spike05-authoring.md`, and `NN-*/out/results.txt`.

Evidence notation: "S05 [7]" means `05-workflow/out/results.txt`, stage 7. Quoted text is the result line.
"Agent call" means the coding agent decided it, not Boris. Section 11 lists every call and who made it.

## 1. Intent and why

A platform team wants an AI agent that lives in its cluster as a managed service. The service must be declared
in Git, isolated from its neighbours, reachable through one controlled entry point, and able to lose its pod
without losing its work. We build that service around Hermes Agent and prove the behaviour.

The service does one job: it reviews pull requests on `ZliaShnur/hermes-reviewer` (Q14b). It posts exactly one
advisory COMMENT review per commit, even when its pod is deleted mid-run.

Grading weights set the priorities:

| Area | Weight | What it means for this design |
|---|---|---|
| GitOps and Kubernetes | 25% | Flux reconciles everything; clear repo layout; least privilege |
| Agent runtime | 25% | Hermes, kagent and agent-sandbox fit together, and the fit is argued |
| Workflow and persistence | 20% | Unattended, survives interruption, useful review |
| Networking and security | 15% | Ingress and egress controlled and proven; secrets handled properly |
| Communication | 15% | Instructions that work the first time; decisions that show judgement |

The assignment says: "A small solution that works end to end beats a large one that does not. If time runs short,
cut scope." Every build choice below follows that rule. Port what the spikes proved; add only what the
assignment requires.

## 2. Goals, non-goals, anti-goals

Goals:
- A fresh Linux (or WSL) machine with Docker reaches the working state from the README in about 20 minutes (Q30).
- Flux is the only route into the cluster after the bootstrap script.
- Hermes runs in an agent-sandbox Sandbox under gVisor and gets its tasks only through kagent (Q7).
- The PR review runs unattended: trigger, collect, review, publish. Each step leaves a record on the PVC.
- Deleting the Hermes pod mid-run still yields exactly one review per commit, and earlier runs stay listed.
- Default-deny networking with one shown allowed and one shown blocked connection.
- No key or token in Git in plain text.

Non-goals:
- Multi-node clusters, HA, or production storage. One kind node is enough ("A local cluster is enough").
- More than one workflow. More than one Hermes instance.
- A GitHub App. The fine-grained PAT is the v1 identity; the App is "next" (Q4).
- Testing Anthropic. It ships as a config example marked "not tested" (Q27b).
- More than one bonus item (assignment: "pick one at most").

Anti-goals (things we will refuse to do even if they look easy):
- Give Hermes a GitHub token, internet access, a terminal, or a Kubernetes ServiceAccount token.
- Let the bot approve, request changes, merge or push.
- Run `kubectl apply` or `helm install` by hand after the bootstrap.
- Assume a fast Docker Hub pull.

## 3. Constraints

- Time: 3 to 4 working days from 17 Dec (Q1). Deadline about Tue 22 or Wed 23 Dec. Today is Sun 20 Dec.
- Graders run Linux with some GPU (Q29). Model = Ollama or OpenRouter, switchable with one setting.
- Clean machine in about 20 minutes. The cluster is a local kind cluster created by the bootstrap script (Q30).
- Slow and variable internet on Boris's link. Hermes pulls failed 10 times over 7.5 h on 18-19 Dec. The design
  pre-fetches every image with a resumable fetcher and pins by digest (decisions file, 18-19 Dec entry).
- Pinned versions proven by the spikes:

| Item | Version / digest | Evidence |
|---|---|---|
| kind | v0.33.0 | S01 versions line |
| kind node | `kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5` | S01 "node image" |
| gVisor | `release-20261214.0`, platform ptrace | S01 versions line, "Pod runs under gVisor in kind" |
| agent-sandbox | v1.0.15 (`agents.x-k8s.io/v1beta1`) | S03 "agent-sandbox controller image: ...:v1.0.15" |
| kagent | 0.10.7 charts `kagent-crds` + `kagent`, CLI 0.10.7 | S04b [2] "Helm release kagent = kagent-0.10.7, deployed" |
| kagent controller | `ghcr.io/kagent-dev/kagent/controller:0.10.7`, sha256:5a96e98c4a86baa34490378b5feee5f22d22ac20ad615678711b2a30eb240860 | S04b facts/images.txt |
| kagent UI | `ghcr.io/kagent-dev/kagent/ui:0.10.7`, sha256:34f2119254a25a92b4e9431d6579443155ad595acf678bd1a58955f3084d93a6 | S04b facts/images.txt |
| Postgres (kagent) | `postgres:18.6-alpine3.23`, sha256:f1031bf693d8d60b0a0380c51a3510607c7a93c7c1d18bf7af94a3a8dbeb40b8 | S04b facts/images.txt |
| LiteLLM | `ghcr.io/berriai/litellm:v1.108.33`, top sha256:3cb4df70b7ef8029c6b8cbf7421b11b96e4eee9636bb8e49bdf47f4737eef35c, amd64 sha256:a9c487ffaaa8f941fde76ddedb7535e258a1b9468190e8fdecf1127e39c455c2 | S05 facts/litellm-image.txt |
| Hermes | `nousresearch/hermes-agent:stable`, linux/amd64 sha256:b0e5bdb038494622edd69233e3878742acd71a76627f5af0539528a54511b650 (index 23c880e74ba7...) | handoff "Hermes facts"; S02 "Hermes image pinned by digest" |
| Relay and pr-bridge base | `python:3.13-alpine@sha256:2dafa4c95926379dcc636436837cce19e084c7c42cf65f141e011529febca06e` | S05 facts/images.txt |

  Not pinned by any source yet: Flux, Envoy Gateway, Gateway API CRDs, SOPS, age. The builder pins them from
  their release pages on day one and records them in `versions.md`. None of them was spiked (Q36).
- WSL quirks (Boris's machine only; Linux graders do not hit them):
  - gVisor systrap fails on WSL kernel 6.6.87.2 ("creating process: out of memory"). ptrace works.
  - Mirrored networking: WSL and Windows share 127.0.0.1 ports. Windows holds 8080 and Ollama holds 11434.
    So the entry port is 18080 and the model relay listens on 172.30.0.1:11435.
  - The distro stops when WSL is idle. Scripts must start the node and the relay, then wait for API and DNS.

## 4. Requirements traceability

Status: **proven** = a spike result shows it; **to build** = design only; **open** = not settled or untested.

| # | Requirement / hand-in item | Component | Evidence | Status |
|---|---|---|---|---|
| R1a | Flux reconciles controllers, agent, config, policies | `clusters/local` Kustomizations | none (no Flux spike, Q36) | to build |
| R1b | No manual apply/install after bootstrap | bootstrap.sh + Flux | none | to build |
| R1c | Fresh cluster from documented steps, versions pinned | README, versions.md, prefetch | digests in S04b/S05 facts/images.txt. S04b [2] (helm from cached tgz) does not prove the Flux path: helm-controller pulls the OCI charts and controllers pull images at reconcile time (section 10.2, A13) | to build |
| R2a | Hermes runs in the cluster, isolated by agent-sandbox | Sandbox `hermes-r`, gVisor | S02 "[B] Sandbox Ready under gVisor", "[B] pod kernel is gVisor" | proven |
| R2b | Registered in kagent; a task can be sent through kagent | BYO Agent + relay | S04b [4] "kagent invoke returns Hermes' reply containing 'ready'"; S05 [4] "smoke A2A call through kagent returns text from Hermes" | proven |
| R2c | Least privilege in the cluster | no SA token, non-root, gVisor, NetworkPolicy | S02 "[B] Hermes writes its state as non-root"; spike manifests set `automountServiceAccountToken: false` | proven (pods); policies to build |
| R2d | Least privilege on GitHub | bot PAT only in pr-bridge, COMMENT-only, no Contents write (A12) | S05 [3] "COMMENT-only: /publish with event APPROVE rejected (422, github_calls 0)" (code check only; the spike PAT had Contents RW, S05 README "Token permissions") | COMMENT-only proven; least-privilege PAT scope to build |
| R3a | One intentional entry point | Envoy Gateway on 127.0.0.1:18080 | S01 "Entry point is NOT reachable on the LAN address" (NodePort test, not Envoy) | to build (Envoy open) |
| R3b | Agent namespace denies by default, explicit allows | NetworkPolicies | S01 22:22 re-run: 11 of 11 network checks PASS on a gVisor client | proven (test ns); real ns to build |
| R3c | Show one allowed and one blocked connection | `check-network.sh` | S01 "Allowed: client -> model relay (Ollama)", "Still blocked: client -> Kubernetes API" | to build |
| R4a | Memory, history, run history survive pod deletion | PVC from volumeClaimTemplates | S03 [2] "same PVC (name and UID) after pod deletion", "follow-up in contextId spike03-ctx-1 contains ORCHID-7"; S05 [8] "journal on the PVC holds both runs" | proven |
| R4b | Survive rescheduling | same as pod delete on one node | S03 [2] (single node); local-path PVs are node-bound | proven for one node; stated limit |
| R4c | Survive a full rollout | roller (section 7.3) | S03 [4] "controller replaced the pod after the podTemplate annotation change: no" | open (mechanism to build) |
| R4d | Configuration comes from Git | ConfigMaps from Flux | S03 [4] "changed ConfigMap visible in the mounted /etc/hermes/config.yaml" | to build |
| R5a | Unattended, from a PR event (webhook preferred, or polling) | pr-bridge polling + smee | S05 [5] "pr-bridge sent the task for ddfdc34c6ddf through kagent" (polling only) | polling proven; smee open |
| R5b | At least three steps, each leaves a record | plugin journal | S05 [5] "journal: collected -> reviewed -> published, each step recorded by a tool call" | proven |
| R5c | Pod deleted mid-run: review arrives exactly once per commit | journal + lease + marker | S05 [7] "exactly ONE review with marker for 4063a6516ecd", "plugin resumed from the journal in the new process" | proven |
| R5d | Earlier runs still listed | `pr_review_list_runs` | S05 [8] "reply lists commit ddfdc34 and 4063a65" | proven |
| R5e | Script opens a sample PR with known problems | `open-sample-pr.sh` | S05 [3] "open-sample-pr.sh opened a [spike05] PR" | proven (spike); port |
| R5f | Review guide in the repo; finding = file + line + severity + suggestion | `REVIEW_GUIDE.md`, save_review validation | S05 [5] "findings have file + line + severity + suggestion (journal review, 7 findings)" | proven |
| R5g | Only advises: never approves, merges, pushes | bridge COMMENT-only; bot PAT Contents read (A12) | S05 [5] "no APPROVED / CHANGES_REQUESTED review", "PR is still open and not merged"; S05 [3] COMMENT-only check. The spike PAT had Contents RW, so "cannot push" is not proven | COMMENT-only proven; PAT scope to build (day-one push probe -> 403) |
| R5h | PR content treated as untrusted | delimiters, SOUL.md, no tools beyond pr_review | S05 [5] "known problems flagged: ... injection attempt: yes" | proven |
| R6 | No secret in Git in plain text; explain how secrets arrive | SOPS + age | S05 [3] "bridge log carries no GitHub token"; S05 [4] "relay log carries no peer token" | SOPS to build |
| H1 | The system: Flux tree, bootstrap and teardown scripts, real commit history | repo | none | to build |
| H2 | README: inputs, run, trigger review, check persistence and network | README.md | none | to build |
| H3 | One-page decision record: diagram, choices, rejected alternatives, one failure, next | `docs/decision-record.md` | content in sections 5, 6, 11 | to build |
| H4 | Demo: bootstrap from Git, a PR reviewed, pod deletion with recovery | `docs/walkthrough.md` + live demo (Q5) | none | to build |
| B | Bonus: custom Hermes plugin tool `render_diff` | plugin + separate render pod (A15) | none | design deferred until the core is done (A15); build last, first to cut (Q15) |

## 5. Architecture

### 5.1 Components

the spike folders`
 Grader / Boris (127.0.0.1 only)
        |  http://127.0.0.1:18080  (kind extraPortMapping -> NodePort 30080)
        v
 [envoy-gateway-system] Envoy Gateway -- routes only: kagent UI, kagent A2A (/api/a2a/...)
        |
        v
 [kagent] kagent controller :8083 (0.10.7) + UI + Postgres (bundled, 500Mi PVC)
        |  A2A 0.3 message/send  -> http://hermes-review.kagent:8080/
        v
 [kagent] relay pod (BYO Agent "hermes-review", runc, hardened)
        |  A2A 1.0 SendMessage + Bearer <peer token "kagent-relay">
        v
 [hermes-review] Sandbox hermes-r (gVisor, uid 10000, no SA token, PVC /opt/data)
        |  Hermes gateway + pr-review plugin (tools: collect, save_review, publish, list_runs)
        |-- model calls ------------> [llm-gateway] LiteLLM :4000, alias "reviewer"
        |                                   |--> Ollama (host relay 172.30.0.1:11435)   [egress]
        |                                   '--> OpenRouter (not tested)                [egress]
        '-- /collect, /publish -----> [review] pr-bridge :8080 (PAT holder, no LLM)
                                            |--> api.github.com :443                    [egress]
                                            '--> kagent controller :8083 (sends tasks)
 GitHub PR events --> smee.io --> smee client --> pr-bridge /webhook   (unproven; polling every 60 s is the backstop)
 Flux (flux-system) <-- GitHub fork of ZliaShnur/hermes-reviewer
the spike folders`

Namespaces: `flux-system`, `agent-sandbox-system`, `envoy-gateway-system`, `kagent`, `hermes-review`, `review`,
`llm-gateway`. The spike 05 namespace names are kept (S05 manifests/namespaces.yaml).

### 5.2 One request, end to end

This is the path S05 ran green (S05 SUMMARY "90 PASS, 0 FAIL, 0 STOP, 458s total"), plus the webhook front.

1. A commit lands on a PR head. smee forwards the `pull_request` event to pr-bridge (to build). Independently,
   pr-bridge polls open PRs every 60 s (`POLL_S=60`).
2. pr-bridge lists the PR's reviews. If a review carries the marker `<!-- hermes-review commit:<sha> -->`, it skips.
   Otherwise it sends one A2A `message/send` to `http://kagent-controller.kagent:8083/api/a2a/kagent/hermes-review/`.
   The task text names repo, PR number and commit SHA, and tells Hermes to start with `pr_review_collect`.
   One task is in flight at a time. A failed or unfinished commit is re-sent after 60 s, at most 8 times.
3. kagent forwards the call to the relay on :8080 with A2A 0.3 (`message/send`, role `user`, `A2A-Version: 0.3`,
   no Authorization header) (S04b [4] "what kagent sent the relay").
4. The relay drops any inbound Authorization header and calls Hermes `SendMessage` with `A2A-Version: 1.0`,
   role `ROLE_USER`, blocking, contextId forwarded, and `Authorization: Bearer <peer token>`
   (S04b [4] "called Hermes SendMessage A2A-Version 1.0 (HTTP 200)").
5. Hermes accepts the named trusted peer `kagent-relay` (S05 [4] "a2a_audit.jsonl names peer kagent-relay").
   The A2A session has only the `pr_review` toolset.
6. `pr_review_collect` asks pr-bridge `/collect` for PR metadata and the numbered diff. It stores them in the
   journal (status `collected`) and returns the diff inside `<<<BEGIN UNTRUSTED PR CONTENT>>>` delimiters, the
   review guide, and a `next` field.
7. The model reviews by the guide (calls go through LiteLLM alias `reviewer`) and calls `pr_review_save_review`.
   The plugin validates every finding and stores the review (status `reviewed`).
8. `pr_review_publish` sends the stored review to pr-bridge `/publish`. pr-bridge, under one lock, re-checks the
   marker, then POSTs one `event: COMMENT` review with `comments[]` (path, line, side RIGHT) for findings on diff
   lines; the rest go in the body. The journal records `published`.
9. The reply travels back through relay and kagent to pr-bridge, which records the attempt.

Measured on PR #3: 78 s from "polling on" to the review on GitHub (S05 [5] "end-to-end seconds"); the task took
64 s (S05 [5] "task_result ... seconds 64").

### 5.3 Trust boundaries and runtimes

| Pod | Runtime | Why |
|---|---|---|
| Hermes (Sandbox hermes-r) | gVisor (`runtimeClassName: gvisor`) | Runs model-driven code paths on untrusted PR text. Strongest isolation we have. |
| relay | runc, hardened (uid 65532, read-only root, caps dropped, seccomp RuntimeDefault) | `byo.deployment` rejects `runtimeClassName`: "strict decoding error: unknown field". Agent type BYO has no runtimeClassName (S04b [3]); kagent 0.10.7 also ships a `SandboxAgent` CRD whose controller RBAC covers `agents.x-k8s.io` sandboxes; not examined yet (CRD text says 'on Agent Substrate', values say Substrate unsupported on 0.10.x). Pending Boris's decision on a 1-hour timebox (open item 16). |
| pr-bridge | runc, hardened (uid 65532, read-only root) | No LLM; deterministic code; holds the PAT |
| LiteLLM | runc, caps dropped, seccomp RuntimeDefault | Image user not verified non-root (spike05-authoring assumption 5) |
| kagent, Envoy, Flux, agent-sandbox | runc, chart defaults | Third-party controllers |

Boundaries:
- Untrusted: PR content (title, body, diff, comments). It enters only through `/collect` into Hermes.
- Hermes is the only component that reads untrusted text with a model. It has no GitHub token, no internet, no
  Kubernetes token, and no terminal, file, browser, web or code tools.
- pr-bridge is the only GitHub writer. It never trusts model output: event is forced to COMMENT, and model text
  cannot forge the marker (`<!--` and `-->` are escaped).
- The host boundary: the entry point binds 127.0.0.1 only (S01 "Entry point is NOT reachable on the LAN address").

## 6. Approaches considered

### 6.1 kagent 1.0.2 (Substrate) vs 0.10.7 — picked 0.10.7

| | kagent 1.0.2 | kagent 0.10.7 |
|---|---|---|
| Status | current GA line | superseded by 1.x, CVE fixes only, no EOL date (kagent-0.10.md §1) |
| Footprint | 15 images incl. Substrate, Postgres, object store, agentgateway (S04 facts) | controller, UI, Postgres, our relay (S04b [2]) |
| Result on WSL | Agent never Ready: `GoldenActorCrashed`; atelet `runsc start` exit 128, systrap "out of memory" (S04 [4] FAIL, Q34) | Agent Ready in 16 s (S04b [3]); invoke 10 s (S04b [4]) |
| Can BYO target an existing Service? | no (v1alpha3 has no agent URL field, decisions 12:53) | no (S04b [2] "BYO can point at an existing Service URL: NO") |

Substrate downloads its own gVisor and exposes no ptrace setting. Boris's timebox rule (Q32) fired, so the agent
switched (Q34). A grader on plain Linux might run 1.0.2, but we cannot demo it here.
Upgrade path: move to 1.x when Substrate exposes a gVisor platform setting. The relay then goes, because 1.x
speaks A2A 1.0 natively and the Hermes side is unchanged. The decision record must say this (Q34).

### 6.2 Relay vs direct Service — relay (for Agent type BYO; SandboxAgent not examined)

Neither kagent version can point a BYO Agent at an existing Service. 0.10.7 always creates a Deployment and
Service named after the Agent and dials `http://<agent>.<ns>:8080` (kagent-0.10.md §3). Running Hermes itself as
the BYO Deployment would lose agent-sandbox, gVisor and the Sandbox PVC. So kagent runs a thin relay, and Hermes
stays in the Sandbox. The relay also translates A2A 0.3 to 1.0, which 0.10.7 needs anyway.
Q7 said "relay dropped if BYO can target an existing Service". Spikes 04 and 04b showed it cannot.
Not settled: Agent type BYO has no runtimeClassName (S04b [3]); kagent 0.10.7 also ships a `SandboxAgent` CRD whose controller RBAC covers `agents.x-k8s.io` sandboxes; not examined yet (CRD text says 'on Agent Substrate', values say Substrate unsupported on 0.10.x). Pending Boris's decision on a 1-hour timebox (open item 16). If SandboxAgent works, the separate runc relay pod may go; if not, the
decision record says it was checked and why it was rejected.

### 6.3 Who owns the workflow — Hermes via plugin (picked) vs bridge-driven vs Hermes-native GitHub

| Option | For | Against |
|---|---|---|
| Hermes owns collect, review, publish through our `pr-review` plugin; pr-bridge = trigger + token holder (Q8) | The agent is the workflow engine the assignment grades; steps are tool calls with a journal; resume lives next to the state | Model must drive tools from an A2A task (proven: S05 [5]) |
| Bridge runs the steps and only asks Hermes for findings | Simpler resume | Hermes becomes a stateless function; weak "agent runtime" story |
| Hermes webhooks/cron + bundled `github` skill (`gh`) | Built in (research hermes.md §4) | Hermes would hold the GitHub token and need internet and a terminal: breaks the anti-goals |

### 6.4 Other choices recorded in the decisions file

- **gVisor platform:** ptrace (agent call, 18 Dec 17:44). systrap fails on the WSL kernel whatever the flags.
  Same isolation model, slower on syscall-heavy work; Hermes mostly waits on the model. Rejected fallback:
  runc + hardened securityContext.
- **Hermes security variant:** B = `runAsNonRoot`, uid/gid/fsGroup 10000, seccomp RuntimeDefault, no SA token,
  emptyDir (Memory) at `/run` for s6 (agent call, spike 02 run 3). Rejected: A (image default user root),
  C (no s6 via `shareProcessNamespace`; works, kept as fallback).
- **A2A auth:** named peer (`A2A_PEER_TOKENS=name:token`, `A2A_TRUSTED_PEERS=name`). A shared bearer token
  identifies the caller by IP, and the caller is then "not trusted" (handoff, spike 02).
- **Model gateway:** LiteLLM in cluster (Q25) instead of Hermes calling Ollama directly (spikes 02-04b did that).
  One alias means a provider switch is one Git change and Hermes never changes (Q29).
- **Trigger:** webhook via smee (preferred by the assignment) plus 60 s polling backstop (handoff "Architecture").
  Rejected for v1: cloudflared (random URL), ngrok (account), `gh webhook forward` (testing only) (platform.md §4).
- **Secrets:** SOPS + age (Q9). Rejected: Sealed Secrets (key backup), External Secrets (needs a store) (platform.md §3).
- **Entry point:** Envoy Gateway, one 127.0.0.1 port (Q10).
- **Cluster:** kind with kindnet, which enforces NetworkPolicy on gVisor pods (S01). Calico or Cilium only if the
  restart fail-open reproduces (open item, section 12).
- **Bot identity:** fine-grained PAT, repo-only, 30 days; GitHub App is "next" (Q4).
- **Machine:** dedicated WSL distro `hermes-lab` with Docker Engine inside, not Docker Desktop (V1/Q18, Q19).
- **Shipping:** bootstrap script on any Linux/WSL with Docker is the main path (Q30); a tools-only WSL image as a
  GitHub Release asset is the optional Windows shortcut (Q20, Q23, Q23b).

## 7. Component specs

### 7.1 Cluster bootstrap (host level, `scripts/bootstrap.sh`)

The only imperative step. It must be idempotent and print what it waits for.

1. Check prerequisites: Docker running, free port 18080 on 127.0.0.1, disk space, `kind`, `kubectl`, `flux`,
   `sops`, `age` (install pinned binaries with sha256 checks if missing, as S01 `10-install-tools.sh` did).
2. Install gVisor `release-20261214.0` (sha-checked) on the host. Write `runsc.toml` with
   `platform = "${GVISOR_PLATFORM:-ptrace}"`. Default ptrace because it is the proven value; Linux graders may set
   `systrap`.
3. Create Docker network `kind` with subnet 172.30.0.0/16, gateway 172.30.0.1, so the model relay address is fixed
   in Git (decisions, "Model relay address in Git").
4. Create the kind cluster from `bootstrap/kind-config.yaml`: node image by digest, containerd `runsc` handler with
   `ConfigPath = "/etc/containerd/runsc.toml"`, extraMounts for `runsc`, `containerd-shim-runsc-v1`, `gvisor-bin`,
   `runsc.toml`, and extraPortMappings `127.0.0.1:18080 -> 30080` (reference: `01-platform/kind-config.yaml`).
5. Model relay: if `MODEL=ollama`, install a systemd unit running
   `socat TCP-LISTEN:11435,bind=172.30.0.1,fork,reuseaddr TCP:127.0.0.1:11434` (reference:
   `01-platform/ollama-relay.service`). On plain Linux this is unverified; port 11435 is kept so Git is the
   same on WSL and Linux.
6. Pre-load images (section 10.2) into the node, and start the local `kind-registry` serving the pre-fetched
   charts (A13).
7. Secrets: create or reuse the age key, generate internal tokens, encrypt them with SOPS (section 7.4).
8. `flux install` at the pinned version, create Secret `flux-system/sops-age`, apply the GitRepository (the
   grader's fork, public HTTPS, no write access needed) and the root Kustomization.
9. Wait for every Kustomization Ready, then for DNS and Service routing (handoff open item 2), then print the
   README's next command.

The RuntimeClass `gvisor` (`handler: runsc`) is reconciled by Flux, not created by the script.

### 7.2 Flux layout

the spike folders`
clusters/local/
  flux-system/            # gotk sync: GitRepository + root Kustomization
  infrastructure.yaml     # Kustomizations: crds -> controllers -> platform
  apps.yaml               # Kustomizations: llm-gateway, hermes, kagent-agents, review (dependsOn platform)
infrastructure/
  sources/                # HelmRepository (OCI) kagent; Envoy Gateway source
  crds/                   # Gateway API CRDs; HelmRelease kagent-crds 0.10.7; agent-sandbox CRDs (v1.0.15)
  controllers/            # agent-sandbox controller v1.0.15; HelmRelease kagent 0.10.7 (dependsOn kagent-crds);
                          # HelmRelease Envoy Gateway
  platform/               # namespaces, RuntimeClass gvisor, default-deny + allow NetworkPolicies, Gateway, HTTPRoutes
apps/
  llm-gateway/            # LiteLLM Deployment + Service + ConfigMap (configMapGenerator)
  hermes/                 # Sandbox hermes-r, hermes config + plugin ConfigMaps (generators), roller
  kagent-agents/          # Agent hermes-review (BYO relay) + peer-token Secret
  review/                 # pr-bridge Deployment + Service, smee client
secrets/                  # *.sops.yaml only; .sops.yaml at repo root
plugin/pr-review/         # plugin.yaml, __init__.py, core.py, REVIEW_GUIDE.md, SOUL.md, selftest.py
images/relay/, images/pr-bridge/   # Dockerfile + source + selftest
scripts/                  # bootstrap, prefetch, demo, open-sample-pr, check-network, check-persistence, teardown
docs/                     # README parts, decision-record.md, walkthrough.md, specs/
the spike folders`

Rules:
- Each Kustomization sets `dependsOn`, `wait: true` and a `timeout` (platform.md §3).
- kagent: one `HelmRepository` `type: oci` pointing at the local `kind-registry` (A13), which holds the charts
  `prefetch.sh` mirrored from `oci://ghcr.io/kagent-dev/kagent/helm`; HelmRelease
  `kagent-crds` version `0.10.7`; HelmRelease `kagent` version `0.10.7` with `dependsOn: kagent-crds`.
  Values from `04b-kagent010/manifests/kagent-values.yaml` plus the `providers: null` overlay
  (S04b [2] "ModelConfigs: (none = providers off)"): bundled Postgres on, all 10 bundled agents off,
  `kagent-tools`, `grafana-mcp`, `kmcp` (controller only) and `oauth2-proxy` off, `controller.a2aClientTimeout: "10m"`.
  Keep kmcp CRDs in `kagent-crds`; the controller watches MCPServer (kagent-0.10.md §2). Flux install of these
  charts is untested (Q36): the first reconcile is the check.
- agent-sandbox v1.0.15: vendor the release's core manifest into `infrastructure/` and record its sha256
  (agent call; see 11.2). Extensions are not needed: we use `Sandbox` only.
- Envoy Gateway: one Gateway with one HTTP listener. Its proxy Service is a NodePort 30080 (so kind's mapping
  makes it 127.0.0.1:18080). Two HTTPRoutes: `/api/a2a/` to `kagent-controller:8083`, `/` to the kagent UI.
  Nothing routes to Hermes, pr-bridge or LiteLLM. Untested: whether the UI needs other controller paths.
- `prune: true` on app Kustomizations, so removing a file from Git removes the object.

### 7.3 Hermes Sandbox (`apps/hermes`)

Port `05-workflow/manifests/hermes-sandbox.tmpl.yaml`. Fixed points:
- `agents.x-k8s.io/v1beta1` `Sandbox` `hermes-r`, `service: true` (Service named after the Sandbox).
- `persistentVolumeClaimRetentionPolicy.whenDeleted: Retain`. S03 [3] "PVC survives Sandbox deletion with the
  same UID (whenDeleted=Retain)" and "recreated Sandbox re-binds the same PVC". `Delete` removes the PVC in 5 s
  (S03 [3b]).
- `volumeClaimTemplates`: `data`, RWO, 5Gi, mounted at `/opt/data` (Hermes state: `state.db`, sessions, memories,
  `a2a_audit.jsonl`, plugin, journal).
- Variant B security (section 6.4) and `runtimeClassName: gvisor`, `automountServiceAccountToken: false`.
- Container args `["gateway", "run"]`. Do not override the entrypoint (s6 is PID 1; hermes.md §1).
- Env: `API_SERVER_ENABLED/HOST/PORT` (8642, for `/health`), `A2A_HOST=0.0.0.0`, `A2A_PORT=9900`,
  `A2A_PUBLIC_URL`, `A2A_AGENT_NAME=hermes-review`, `A2A_REPLY_TIMEOUT=1500`, `PR_BRIDGE_URL`,
  `PR_REVIEW_JOURNAL_DIR=/opt/data/pr-review/journal`. Secrets via `envFrom` Secret `hermes-review-tokens`:
  `A2A_PEER_TOKENS`, `A2A_TRUSTED_PEERS`, `API_SERVER_KEY`, `LITELLM_API_KEY`, `PR_BRIDGE_TOKEN`
  (S05 [2] "Secret hermes-review/hermes-review-tokens has 5 keys").
- Config: ConfigMap mounted read-only at `/etc/hermes` (managed scope). Content from
  `05-workflow/manifests/hermes-config.yaml`: `model.provider: custom`, `base_url` = LiteLLM Service,
  `default: reviewer`, `api_key: ${LITELLM_API_KEY}`, `context_length: 98304`, `gateway.platforms.a2a.enabled: true`,
  `plugins.enabled: [pr-review]`, `platform_toolsets.a2a: [pr_review, no_mcp]`, and `agent.disabled_toolsets`
  (terminal, file, browser, code_execution, delegation, web, cronjob, a2a, computer_use).
- Resources: requests 250m / 512Mi, limit 3Gi memory (spike value).
- Image: by digest (section 10.2).

Restart mechanism (agent call, unverified; see 11.2). The agent-sandbox controller does not roll the pod when the
template changes: S03 [4] "controller replaced the pod after the podTemplate annotation change: no (waited 180 s)",
and it patched the annotation onto the running pod in place. So a Git config change alone never restarts Hermes.
Design:
- ConfigMaps come from kustomize `configMapGenerator`, so their names carry a content hash. A kustomize
  `configurations` entry adds the Sandbox's `spec/podTemplate/spec/volumes/configMap/name` as a name reference.
- A small `hermes-roller` (CronJob every minute, or a one-replica loop) in `hermes-review` compares the running pod's
  `spec.volumes[*].configMap.name` and container images with `Sandbox.spec.podTemplate`. If they differ, it
  deletes the pod. After a manual pod delete the controller recreates the pod from the current template and the
  init container reinstalls the plugin (S03 [2]). That the controller recreates the pod on its own change detection
  is not proven: S03 [4] shows it patched the running pod's annotation in place. It may apply an image change in
  place too (the roller check then never fires), and on a ConfigMap-name change (pod volumes are immutable) it may
  error, loop or leave the pod alone. Its ServiceAccount gets a Role limited to `get/list` Sandboxes and `get/list/delete` Pods in
  `hermes-review`. Hermes itself still has no token.
- Deleting the pod is safe: state persists (S03 [2], S05 [7]).
- Must be tested on day one (A1), with both (a) a container image change and (b) a ConfigMap-name change: the
  change reaches the Sandbox, the controller accepts the template change, what the controller does to the running
  pod is recorded (nothing, in-place patch, error, recreate), and the roller fires once where needed.

### 7.4 Secrets: SOPS + age

| Secret | Namespace | Holder | Source |
|---|---|---|---|
| `github-pat` (file `token`) | review | pr-bridge (file mount 0440, never env) | the grader's fine-grained PAT |
| `pr-bridge-token` | review | pr-bridge | generated |
| `hermes-review-tokens` (5 keys) | hermes-review | Hermes env | generated (`PR_BRIDGE_TOKEN` = bridge token, `LITELLM_API_KEY` = LiteLLM key, peer token) |
| `hermes-review-peer` (key `token`) | kagent | relay env `HERMES_TOKEN` | generated (same peer token) |
| `litellm-keys` (`LITELLM_MASTER_KEY`, optional `OPENROUTER_API_KEY`) | llm-gateway | LiteLLM | generated / grader |
| smee channel URL + webhook HMAC secret | review | smee client, pr-bridge | grader |
| `sops-age` | flux-system | kustomize-controller | created by bootstrap, never in Git |

Flow (agent call, see 11.2): the grader forks the repo. `bootstrap.sh` creates an age key on the grader's machine,
writes its public key into `.sops.yaml` (`encrypted_regex: ^(data|stringData)$`), generates the internal tokens,
reads the PAT from a file path the grader gives, writes `secrets/*.sops.yaml`, and tells the grader to commit and
push them to the fork. It creates `flux-system/sops-age` from the private key. The secrets Kustomization sets
`decryption: {provider: sops, secretRef: {name: sops-age}}`. Boris's own encrypted files use Boris's key and are not
usable by a grader; the README says so. Scripts never put a token on argv or in logs (S05 gh-lib.sh pattern:
header file 0600, `curl -H @file`).

### 7.5 pr-review plugin (`plugin/pr-review`)

Mechanism proven in S05 [2]: "Hermes loaded the plugin: register() wrote loaded.json with 4 tools" and
"Agent Card lists toolset.pr_review with the 4 tools".
- Install: an init container (same Hermes image, `/bin/sh -c`) copies the files from ConfigMap `pr-review-plugin`
  into `/opt/data/plugins/pr-review/` as plain files (no ConfigMap symlinks), writes `/opt/data/SOUL.md`, and
  records `installed-hash`. Hermes discovers user plugins in `$HERMES_HOME/plugins` (`HERMES_HOME=/opt/data`) and
  loads them only when listed in `plugins.enabled`.
- Toolset `pr_review`; names prefixed `pr_review_` (Hermes refuses to shadow built-in names).
- Tools:
  - `pr_review_collect(pr, commit_id)`: from pr-bridge, or the stored copy on resume.
  - `pr_review_save_review(pr, commit_id, summary, findings[])`: validates file, line, severity
    (critical|high|medium|low|info), title, suggestion; max 10 findings (`MAX_FINDINGS = 10`, A14; the spike's
    `core.py` used 15); rejects bad findings with reasons.
  - `pr_review_publish(pr, commit_id[, summary, findings])`: a stored review always wins.
  - `pr_review_list_runs(limit)`: every journal record, old ones included.
- Journal: one JSON file per (repo, PR, commit) at
  `/opt/data/pr-review/journal/<owner>__<repo>__pr<N>__<sha>.json`. Atomic write (tmp, fsync, `os.replace`,
  fsync dir). Fields: `status` (collected, reviewed, published), `steps.<step>.at`, `events[]` (collected, resume
  with skipped steps, lease_taken_over, busy, reviewed, publish_attempt, published, `*_skipped_already_published`,
  save_review_rejected), `data` (PR metadata + numbered diff), `review` (summary + findings).
- Resume: a finished step is never redone. At `collected`, collect returns the stored diff; at `reviewed`, it
  returns "review ready" and the model goes to publish; at `published`, it returns already_published.
- Lease: owner = process id (hostname-pid-uuid) + session. Same process, other live session, under 900 s: `busy`.
  A lease from another process (the pod before a restart) is taken over (S05 [7] journal events).
- Review guide: `plugin/pr-review/REVIEW_GUIDE.md` in the repo, returned by collect. Port the spike text: untrusted
  input rule, what to look for, the five finding fields, at most 10 findings (the same limit the validator enforces,
  A14).
- Untrusted input: PR content reaches the model only inside the collect result, framed by
  `<<<BEGIN UNTRUSTED PR CONTENT` / `<<<END UNTRUSTED PR CONTENT>>>`. SOUL.md (operator layer) says review tasks from
  `kagent-relay` are expected work, and PR text is data. Hermes also frames all inbound A2A text as untrusted and
  filters injection patterns, so the bridge's task text must avoid such phrases (spike05-authoring "A2A inbound
  framing").
- The bridge token comes from env and is never logged or returned.
- Reference implementation: `05-workflow/plugin/{plugin.yaml,__init__.py,core.py,REVIEW_GUIDE.md,SOUL.md,selftest.py}`.
  Drop the spike's `loaded.json` marker or keep it as a health signal; builder's choice.

### 7.6 Relay (BYO Agent `hermes-review`, namespace kagent)

Reference: `04b-kagent010/manifests/relay/relay.py` (282 lines, stdlib Python) and
`05-workflow/manifests/hermes-review-agent.tmpl.yaml`.
- `kagent.dev/v1alpha2` `Agent`, `type: BYO`, `byo.deployment` with image, env `HERMES_URL`,
  `HERMES_TIMEOUT=1500`, `RELAY_STREAM_EVENT=task`, `RELAY_PUBLIC_URL`, `HERMES_TOKEN` from Secret, and the hardened
  `podSecurityContext` / `securityContext` (S04b [3] relay securityContext line).
- Listens on :8080 (fixed by kagent). Serves a static 0.3 card on `/.well-known/agent-card.json` and
  `/.well-known/agent.json` (kagent's readiness probe), and `/healthz`.
- Translation: `message/send` -> `SendMessage`; `message/stream` -> the same blocking call, then one SSE event;
  `tasks/get` -> `GetTask`; roles and parts converted; Hermes `TASK_STATE_*` -> lowercase 0.3 states; contextId and
  messageId forwarded, taskId not. JSON-RPC errors return HTTP 200. Polls `GetTask` every 3 s when no text yet.
- Token: replaces any inbound Authorization header; never logged (S04b [4] "relay log carries no token").
- Logs: one JSON line per request with method, version, ids, status, latency.

### 7.7 pr-bridge (namespace review)

Reference: `05-workflow/pr-bridge/bridge.py` (stdlib) and `manifests/pr-bridge.tmpl.yaml`.
- One replica, `strategy: Recreate`. The publish lock makes check-then-post atomic; replicas must stay 1.
- Endpoints: `/healthz`; `/collect`, `/publish`, `/trigger`, `/control`, `/status` need the internal bearer token
  (S05 [3] "/collect without the internal token -> 401").
- Trigger:
  - Polling every 60 s over open PRs (proven, S05 [5]). Re-send after 60 s, max 8 attempts; one task in flight.
  - Webhook (to build, unproven): an in-cluster smee client forwards to a new `/webhook` endpoint. pr-bridge
    verifies the GitHub HMAC signature (smee is a public relay), accepts `pull_request` opened/synchronize/reopened,
    and runs the same idempotent send. The bridge has no webhook endpoint today. If smee fails, polling still works.
- Filters: a configurable head-branch prefix and a minimum PR number. The real config ignores `spike05/*` heads
  (agent call). Spike PRs #1-#3 also already carry marker reviews.
- GitHub:
  - `/collect`: `GET /pulls/{n}`, compare `base.sha...commit`, per-file numbered patch, commentable RIGHT-side
    lines, `already_published`. `MAX_PATCH_CHARS=60000`.
  - `/publish`: event must be COMMENT (case-insensitive), else 422 with `github_calls: 0`. Under the lock: list
    reviews, skip on marker, POST one review with `commit_id`, body, `comments[]` {path, line, side RIGHT}; a 422
    retries once body-only.
  - Read line comments back through `GET /pulls/{n}/comments`. `/reviews/{id}/comments` has no line/side (S05
    rounds 1-3 check bug, decisions 14:31).
  - No-redirect opener, so the token never follows a redirect.
- Bot PAT (A12): fine-grained, `ZliaShnur/hermes-reviewer` (or the grader's fork) only: Pull requests RW,
  Contents R, Metadata R, 30 days (Q4). Used by pr-bridge only; mounted as a file. Not proven yet: spike 05 ran
  with a PAT that had Contents RW (S05 README "Token permissions"); only the COMMENT-only code check is proven
  (S05 [3]). Day-one test: a contents-write probe with the bot PAT must return 403 (the bot PAT cannot push).
- Sample-PR credential (A12): `open-sample-pr.sh` pushes the branch with the grader's own git credentials, or with
  a second PAT (Contents RW + Pull requests RW, Metadata R) that the grader supplies, and opens the PR with either. It never uses the bot PAT
  to push.
- Task to kagent: its own A2A client with `A2A_TIMEOUT=1500`, not `kagent invoke` (hard 300 s timeout,
  kagent-0.10.md §5).
- Logs: JSON, method/path/status/ms only (S05 [3] "bridge log carries no GitHub token").

### 7.8 LiteLLM (namespace llm-gateway)

Reference: `05-workflow/manifests/litellm-config.yaml` and `litellm.tmpl.yaml`.
- Image by digest (section 3). Args `--config /etc/litellm/config.yaml --port 4000 --num_workers 1`.
  `LITELLM_LOCAL_MODEL_COST_MAP=True`. Master key only, no database. One replica, Recreate.
- One alias `reviewer`. Ollama entry: `openai/qwen3.8:27b` at `http://172.30.0.1:11435/v1`, timeout 1200,
  `max_input_tokens: 98304`, `supports_function_calling: true`. Proven: S05 [1] tool call and
  "review-sized prompt (>=5000 prompt tokens) answered" (22,751 prompt tokens: 118 s in round 2, 73 s in
  round 4, the run in results.txt; plan for ~2 min per large prompt).
- Switching Ollama <-> OpenRouter is one Git commit: swap the active `reviewer` entry and the matching LiteLLM egress
  policy (section 7.9). Add `OPENROUTER_API_KEY` to `litellm-keys` via SOPS. The roller pattern or a
  configMapGenerator hash on the Deployment restarts LiteLLM (a Deployment does roll on template change).
- OpenRouter: tested last, by Boris with his own key (Q31). Until then it is marked "not tested" (Q27b).
  Anthropic: config example, not tested.
- Model requirement: 64K+ context and tool calling (Q26). `qwen3.8:27b` with 96K context ran 100% GPU on 2x RTX 3090.
  A grader with a smaller GPU needs a smaller model or OpenRouter; the README must say so (handoff open item 3).

### 7.9 NetworkPolicies

Default deny (Ingress + Egress, `podSelector: {}`) in `hermes-review`, `review`, `llm-gateway` and `kagent`.
Every namespace also allows egress to kube-dns UDP/TCP 53 (S01 `np-deny.yaml`). Explicit allows:

| # | From | To | Port | Why |
|---|---|---|---|---|
| 1 | kagent relay pod | hermes-review Hermes pod | TCP 9900 | A2A tasks |
| 2 | Hermes | llm-gateway LiteLLM | TCP 4000 | model calls (demo: allowed) |
| 3 | Hermes | review pr-bridge | TCP 8080 | collect / publish |
| 4 | hermes-review roller | kube API | TCP 6443 (API endpoint) | delete the Hermes pod only |
| 5 | review pr-bridge | kagent controller | TCP 8083 | send tasks |
| 6 | review pr-bridge, smee client | non-cluster addresses | TCP 443 | api.github.com, smee.io |
| 7 | llm-gateway LiteLLM | 172.30.0.1/32 | TCP 11435 | Ollama relay (Ollama mode) |
| 7b | llm-gateway LiteLLM | non-cluster addresses | TCP 443 | OpenRouter mode only (replaces 7) |
| 8 | envoy-gateway-system proxy | kagent UI, kagent controller | UI port, TCP 8083 | the entry point |
| 9 | kagent controller | relay pods | TCP 8080 | kagent -> relay |
| 10 | kagent controller, UI | Postgres | TCP 5432 | kagent state |
| 11 | kagent UI | kagent controller | TCP 8083 | UI backend |
| 12 | kagent controller | kube API | TCP 6443 | manages Agent Deployments |

Not allowed, and shown blocked in the demo: Hermes -> api.github.com, Hermes -> kube API (Q11). Hermes has no
other egress at all. Only LiteLLM and pr-bridge (plus its smee client) reach outside the cluster.
kindnet has no FQDN policies, so rule 6 is "TCP 443 to any address outside the pod, Service and node ranges"
(agent call). Rules 4 and 12 need the API server's endpoint address after Service DNAT; the builder reads it from
the `kubernetes` EndpointSlice. Pod labels for kagent's relay Deployment must be read from the live object.
Kubelet health probes and policies: not tested; check them on the first reconcile.
Evidence that kindnet enforces all of this on a gVisor pod: S01 22:22 run, "Default deny: client -> Kubernetes API
blocked", "Allowed: client -> model relay (Ollama)", "Still blocked: client -> internet".

## 8. Persistence and failure behaviour

| Event | What happens | Evidence |
|---|---|---|
| Hermes pod deleted (idle) | Controller recreates it; same PVC name and UID; sessions, memory and journal intact; same-contextId recall works | S03 [2]: Ready 11 s, health 36 s, first A2A reply 151 s |
| Hermes pod deleted mid-run | Bridge attempt fails; re-send; plugin takes the lease over, skips collect, reviews, publishes once | S05 [7]: deleted at `collected` after 62 s; recovery 35 s; attempt 1 failed in 9 s, attempt 2 completed in 44 s; 180 s commit-to-review; one review |
| Forced re-send of a published commit | Plugin skips (`*_skipped_already_published`) | S05 [6] |
| Direct second `/publish` | Bridge marker check returns already_published | S05 [6] |
| Sandbox deleted and recreated | PVC kept (Retain) and re-bound; Service removed and recreated | S03 [3]: Ready 1 s after recreation; same PVC UID |
| Rescheduling | On one kind node this equals a pod delete. kind's local-path PVs are node-bound: on a multi-node cluster the pod could only return to the same node. Production needs network or CSI storage. | S03 [2]; stated limit |
| Config rollout from Git | ConfigMap file updates in place but Hermes does not restart; the roller deletes the pod | S03 [4]; roller unproven |
| kagent invoke on a long task | `kagent invoke` stops at 300 s. pr-bridge uses its own client (1500 s); the controller's client timeout is 10 min. A review that outlasts it is still published; the bridge then sees the marker. | kagent-0.10.md §4-5; S05 values |
| pr-bridge restart | Stateless; GitHub markers are the durable record; next poll resumes | design (S05 restarted the bridge in stage 3) |
| kagent Postgres | Bundled, 500Mi PVC, "dev/eval only". Holds kagent sessions; not needed for the workflow's exactly-once | kagent-0.10.md §2 |

Latency to expect: warm A2A turn 6-10 s (S04b [4]); first turn on a fresh pod 151-183 s in S03, but 5 s smoke and
44 s for the resumed review in S05, with Ollama already warm. The cause of S03's slow first turn is unknown.

The model did not write its own memory entry in S03 ("memory entry source: fallback"); survival of the memory file
is proven, the model's use of memory is not. Workflow run history does not depend on it: the journal holds it.

## 9. Security model

Identities and secrets:

| Identity | Can do | Holds | Cannot do |
|---|---|---|---|
| Hermes pod | Call LiteLLM; call pr-bridge `/collect` and `/publish` | peer token (verifier), API key, LiteLLM key, bridge token | Reach GitHub, internet, kube API; run shell, files, browser, web, code tools; mint a COMMENT with another event |
| relay | Call Hermes A2A | Hermes peer token | Anything else (egress only to Hermes) |
| pr-bridge | Read PRs, post COMMENT reviews on one repo; send tasks to kagent | PAT, bridge token | Approve, request changes, merge (code: COMMENT-only, S05 [3]); push (bot PAT has Contents read, A12; to build, day-one 403 probe) |
| LiteLLM | Call the model provider | master key, provider key | Reach cluster workloads (no egress rule) |
| roller | Delete pods in `hermes-review` | its SA token (Role-scoped) | Read Secrets, touch other namespaces |
| kagent controller | Manage Agent Deployments (chart RBAC) | Postgres creds | — (third-party, accepted) |
| Flux | Apply Git to the cluster | `sops-age` private key | — (cluster-admin by design) |
| Grader | Owns the fork, PAT and age key | PAT file, age key on their machine | — |

What an attacker who controls PR content can do:
- Make the review wrong, noisy or misleading (bad findings, wrong lines, a false summary).
- Try prompt injection. The PR text is delimited and labelled untrusted; the guide says to report it; S05 flagged
  the planted line and did not approve (S05 [5]).
- Cause up to one COMMENT review per commit on that PR, with at most 10 findings (A14). A huge diff is cut at 60,000
  characters.

What they cannot do:
- Approve, request changes, merge or push: pr-bridge rejects any event but COMMENT before calling GitHub
  (S05 [3], proven), and the bot PAT has Contents read only (A12; scope to build, checked by the day-one push
  probe).
- Forge the exactly-once marker: `<!--`/`-->` in model text are escaped.
- Exfiltrate tokens through tools: Hermes has no network path to the internet or GitHub (policy), no shell or file
  tools, and tokens are not in the model's context. Hermes also redacts credentials in outbound A2A replies
  (hermes.md §5).
- Reach other namespaces or the kube API from Hermes: default deny plus no SA token.

Known weak points (go in the decision record):
- The kagent controller runs `auth.mode: unsecure`; anyone on 127.0.0.1 can send tasks. Acceptable for a local
  cluster; the entry point is not on the LAN.
- Hermes holds the LiteLLM master key (no virtual keys without LiteLLM's database). Next: virtual keys.
- `pull_requests: write` technically allows APPROVE; only code prevents it. Next: GitHub App.
- The relay runs on runc, not gVisor. Agent type BYO has no runtimeClassName (S04b [3]); kagent 0.10.7 also ships a `SandboxAgent` CRD whose controller RBAC covers `agents.x-k8s.io` sandboxes; not examined yet (CRD text says 'on Agent Substrate', values say Substrate unsupported on 0.10.x). Pending Boris's decision on a 1-hour timebox (open item 16).

## 10. Operations and hand-in

### 10.1 README path

Main path (Q30): any Linux or WSL machine with Docker.
1. Prerequisites: Docker, about 40 GB disk, a GPU with Ollama and a tool-calling 64K-context model, or an
   OpenRouter key (marked not tested until Q31 passes). State the GPU need plainly (handoff open item 3).
2. Fork `ZliaShnur/hermes-reviewer`. Supply two GitHub inputs (A12): (a) the bot PAT, fine-grained, fork only,
   Pull requests RW, Contents R, Metadata R, used only by pr-bridge; (b) for the sample-PR script, your own git
   push credentials for the fork, or a second fine-grained PAT with Contents RW + Pull requests RW + Metadata R.
3. `scripts/prefetch.sh` (resumable; can run first on a slow link).
4. `scripts/bootstrap.sh --repo <you>/hermes-reviewer --pat-file <path> [--model ollama|openrouter]`.
5. Commit and push the generated `secrets/*.sops.yaml`; bootstrap waits for Flux.
6. Optional webhook: create a smee channel, add the repo webhook (pull_request, JSON, the printed secret).
7. Trigger: `scripts/open-sample-pr.sh`; watch `scripts/demo.sh status`.
8. Persistence: `scripts/check-persistence.sh` (deletes the Hermes pod mid-run, shows one review and list_runs).
9. Network: `scripts/check-network.sh` (one allowed, one blocked, printed).
10. `scripts/teardown.sh`.

Optional Windows shortcut: the tools-only WSL image (`wsl --export` of a distro built by the setup scripts; no
cluster, no tokens) as a GitHub Release asset (Q20, Q23 with the agent's export call, Q23b). Lowest priority.

### 10.2 Image pre-fetch

- `prefetch.sh` uses the spike fetcher (`02-hermes-sandbox/fetch-image.py`, `fetch-oci.py`): layer by
  layer, HTTP Range resume across runs, IPv4, sha256-verified, into a local cache. Then `ctr import` into the node.
- Hermes: 1.45 GB download, 5.9 GB unpacked (handoff). The others are small (LiteLLM 418 MB, controller 42 MB,
  UI 136 MB, Postgres 119 MB; S04b/S05 facts/images.txt).
- Relay and pr-bridge: built locally by bootstrap from the pinned base digest, tagged with a content hash that is
  committed in Git, then `kind load` (agent call). Bootstrap fails if the built tag differs from Git.
- Manifests reference images by digest. Open: the spikes imported images under local names
  (`hermes-agent:local`, `imagePullPolicy: Never`) and LiteLLM fell back to its tag (S05 [1] "LiteLLM image ref
  used: ...:v1.108.33 (tag ...)"). The builder must make the node resolve the original repo digest after
  `ctr import`, or fall back to tag + `IfNotPresent` with the digest checked by the script.
- Flux reconcile-time pulls (agent call A13). The spike evidence (S04b [2], helm from cached tgz) does not cover
  what Flux pulls at reconcile time: the `kagent-crds` and `kagent` OCI charts (helm-controller), the Flux
  controller images, the Envoy Gateway images (and its chart, if installed as a HelmRelease) and the agent-sandbox
  images. `prefetch.sh` fetches all of them. Images are imported into the kind node like the others. Charts are
  pushed to a local `kind-registry` (registry image pinned and pre-fetched too) and Flux reads them from there
  through an OCI `HelmRepository`. Rejected: documenting an online requirement for the first reconcile.

### 10.3 Scripts

| Script | Does |
|---|---|
| `bootstrap.sh` | section 7.1 |
| `prefetch.sh` | section 10.2 |
| `open-sample-pr.sh` | Port of S05's: new branch under its own prefix (e.g. `sample/<UTC ts>`), file `samples/user_lookup.py` with known problems (SQL concat, hard-coded password, `eval` of a file, unchecked file handling, a prompt-injection comment); `--second-commit N` adds shell injection, a swallowed exception, SQL `%` formatting. Never writes the default branch, never merges, refuses other heads. Pushes with the grader's own git credentials or a second Contents-RW PAT the grader supplies, never the bot PAT (A12). |
| `demo.sh` | status, trigger, wait for the review, print the review URL and the journal |
| `check-persistence.sh` | push a commit, wait for `collected`, delete the pod, wait, show one review per commit and `list_runs` |
| `check-network.sh` | from the Hermes pod: LiteLLM allowed; api.github.com and kube API blocked |
| `teardown.sh` | delete the kind cluster and the model relay unit; leave GitHub alone |
| `cleanup-github.sh` | by hand only: delete `spike05/*` branches at hand-in (Q38) |

All scripts start the node and relay if stopped, then wait for API, DNS and Service routing (handoff).

### 10.4 Demo and decision record

- Demo (Q5): a written walkthrough `docs/walkthrough.md` with real terminal output (bootstrap from Git, a PR being
  reviewed, the pod deletion with recovery), plus a live demo.
- Decision record (one page): the diagram from 5.1; the choices (section 6); rejected alternatives; "what did not
  work the first time": gVisor systrap on WSL, kagent 1.0.2 Substrate, slow Hermes pulls (10 failures in 7.5 h),
  and spike check bugs (wrong review-comments endpoint, `/v1/models` read before routing, journal read too early);
  what next: GitHub App, kagent 1.x, LiteLLM virtual keys, network storage, Calico/Cilium if fail-open reproduces.
- Real commit history: create the real repo content on `main` of `ZliaShnur/hermes-reviewer` now and commit in
  small steps. Spike PRs #1-#3 stay open as evidence until hand-in, then `cleanup-github.sh` deletes their
  branches; the PRs and reviews stay visible (Q38).

## 11. Decisions made

### 11.1 From the decisions file (attribution copied exactly)

| # | Decision | Whose call |
|---|---|---|
| Q1 | 3-4 working days. Get the end-to-end path working first | Boris |
| V1/Q18 | Dedicated WSL2 Ubuntu distro `hermes-lab`. Windows stays clean | agent (Boris: GPU is a must) |
| Q19 | Docker Engine inside the distro (not Docker Desktop, not Podman) | Boris |
| Q13/Q22 | Model: `qwen3.8:27b` on Windows Ollama (2x RTX 3090, 100% GPU, 96K ctx, ~42 tok/s warm). Low temperature set in our config | Boris |
| Q4 | Bot token: fine-grained PAT, submission repo only (PR RW, contents R, metadata R), 30-day expiry, lives only in pr-bridge. GitHub App = "next" | agent, accepted |
| Q5 | Written walkthrough with real terminal output, plus a live demo | Boris |
| Q6 | All work in `C:\Dev\Hermes` | Boris |
| Q7 | kagent is the only way tasks reach Hermes; BYO A2A relay forwards to the Sandbox Service (relay dropped if BYO can target an existing Service) | agent, accepted |
| Q8 | Hermes owns collect -> review -> publish via our `pr-review` plugin, journal on its PVC. pr-bridge = trigger + token holder, no LLM | agent, accepted |
| Q9 | Secrets: SOPS + age | agent, accepted |
| Q10 | Envoy Gateway, one port on 127.0.0.1, routes kagent UI + A2A only | agent, accepted |
| Q11 | Default-deny per namespace. Demo: Hermes -> llm-gateway allowed; Hermes -> api.github.com and -> kube API blocked | agent, accepted |
| Q14 | Public repo `hermes-k8s-reviewer`, reviewer forks it (superseded by Q14b) | agent, accepted |
| Q15 | Bonus: `render_diff` plugin tool, only after the full workflow works; first to cut | agent, accepted |
| Q16 | Spikes in order, scripts + expected output in the spike folders, Boris runs them in the distro | agent, accepted |
| Q20 | Downloadable image holds tools only (no cluster, tokens, keys). Bootstrap builds the cluster from the fork | agent (Boris asked agent to decide) |
| Q23 | Image built from a Dockerfile in the repo, shipped as a GitHub Release asset, `wsl --import` | Boris |
| Q24 | Mirrored WSL networking; fixed in-cluster upstream via a relay in the distro. Fallback: NAT + firewall rule scoped to the WSL subnet | agent (Boris asked agent to decide) |
| Q25 | LiteLLM as in-cluster model gateway, image pinned by digest | Boris |
| Q26 | Any LiteLLM provider: Ollama, Anthropic, OpenRouter, OpenAI-compatible. Requirement on the model: 64K+ context and tool calling | Boris |
| Q27 | Tested end to end: Ollama + OpenRouter (superseded by Q27b) | agent, accepted |
| - | Model relay address in Git: fixed Docker network `kind` 172.30.0.0/16, relay on 172.30.0.1 (port later 11435) | agent |
| Q28 | Spike plan stays as is for now; decide after 04 whether to merge 05/06/08 and skip 07 | Boris |
| Q27b | OpenRouter is NOT tested. Only Ollama is tested end to end; OpenRouter and Anthropic ship as config examples marked "not tested" (replaces Q27) | Boris |
| Q23b | Shipping stays as planned: WSL image with tools only, GitHub Release asset | Boris |
| Q29 | Graders: Linux with some GPU. Model = Ollama or OpenRouter, switchable with one setting (LiteLLM alias; Hermes never changes) | Boris |
| Q30 | README main path = bootstrap script on any Linux (or WSL) machine with Docker; it creates the local kind cluster itself. WSL image = optional Windows shortcut | Boris |
| Q31 | Remaining spikes first; one OpenRouter smoke test (switch, one review-sized reply, switch back; Boris enters the key) goes LAST | Boris |
| Q32 | Timebox kagent 1.0.2: current round plus ONE fix round, else switch to 0.10.x and record why | Boris |
| Q33 | Research kagent 0.10.x in parallel (read-only) | Boris |
| Q34 | Switch to kagent 0.10.7; relay translates A2A 0.3 <-> 1.0 and adds the peer token; record superseded status and upgrade path | agent (Boris's Q32 rule) |
| Q35 | Merge spikes 05, 06, 08 into one end-to-end spike `05-workflow` | Boris |
| Q36 | No spike for Flux + SOPS; built straight into the real repo; kagent 0.10.7 OCI chart via Flux checked on the first reconcile | Boris |
| Q37 | Spike GitHub target = throwaway repo; PAT in a file; the agent passes only the path and never reads or prints it | Boris |
| Q14b/Q37b | Submission repo **`ZliaShnur/hermes-reviewer`** (public; replaces Q14). Spike 05 uses it; spike branches `spike05/*`, titles `[spike05]`, never merged; `cleanup-github.sh` by hand | Boris (repo), agent (branch rule) |
| Q38 | Spike PRs stay open until hand-in as evidence; at hand-in delete `spike05/*` branches with `cleanup-github.sh` | Boris |

Agent calls recorded in the decisions file's "Open" log (not in the Settled table):

| Call | Whose call |
|---|---|
| gVisor `platform=ptrace` (Docker runtimeArgs + kind `runsc.toml`) | agent |
| Model relay moved to 172.30.0.1:11435 (Windows Ollama holds 11434 under mirrored networking) | agent |
| Hermes security variant B | agent |
| Resumable layer-by-layer image fetcher; `docker pull` opt-in | agent |
| Q23 consequence: the WSL image is `wsl --export hermes-lab` of a script-built distro, not a Dockerfile build | agent |

### 11.2 New agent calls made in this design (not yet approved by Boris)

Each is the agent's call. Boris can overrule any of them at review.

| # | Call | Reason |
|---|---|---|
| A1 | `hermes-roller` deletes the Hermes pod when the Sandbox template's ConfigMap names or images differ from the pod | S03 [4]: no rollout from template changes; Flux cannot restart a Sandbox pod |
| A2 | ConfigMaps via kustomize `configMapGenerator` (hash names) plus a name-reference config for Sandbox | Gives the roller a Git-derived change signal |
| A3 | Default deny in `hermes-review`, `review`, `llm-gateway`, `kagent`; controller namespaces keep chart defaults in v1 | Q11 scope with least work; controllers need kube API |
| A4 | pr-bridge and smee egress = TCP 443 to non-cluster addresses; LiteLLM egress switches with the provider | kindnet has no FQDN policies |
| A5 | Grader secrets flow: bootstrap makes an age key, generates internal tokens, encrypts into the fork; grader pushes | Q9 + Q14 fork model; Boris's key cannot serve graders |
| A6 | Relay and pr-bridge images built locally by bootstrap from the pinned base, content-hash tag in Git | No registry dependency on slow links |
| A7 | agent-sandbox v1.0.15 vendored as a release manifest in Git, with its sha256 | Smallest Flux surface |
| A8 | Real bridge ignores `spike05/*` heads; keeps the spike's marker format; sample branches use their own prefix | Spike PRs stay open until hand-in (Q38) |
| A9 | kagent `auth.mode` stays `unsecure`; entry bound to 127.0.0.1 | Local cluster; documented weak point |
| A10 | gVisor platform is a bootstrap setting, default ptrace | Proven value; Linux graders may choose systrap |
| A11 | Envoy routes `/api/a2a/` to the controller and `/` to the UI | Q10 "UI + A2A only" made concrete |
| A12 | Two GitHub credentials. (a) Bot PAT for pr-bridge only: fine-grained, repo-only, Pull requests RW, Contents R, Metadata R. (b) `open-sample-pr.sh` pushes the branch with the grader's own git credentials (or a second PAT the grader supplies: Contents RW + Pull requests RW + Metadata R) and opens the PR with either. README 10.1 lists both. Day-one test: bot PAT contents-write probe -> 403 | Spike 05's PAT had Contents RW; only COMMENT-only enforcement is proven (S05 [3]) |
| A13 | Pre-fetch what Flux pulls at reconcile time (kagent OCI charts, Flux, Envoy Gateway and agent-sandbox images): images into the kind node, charts served from a local `kind-registry` as an OCI `HelmRepository` | Slow link; S04b [2] used cached tgz with helm, not Flux |
| A14 | One findings limit everywhere: 10 (REVIEW_GUIDE.md, 7.5, 9, plugin `MAX_FINDINGS`) | Spike guide said 10, spike code used 15 |
| A15 | `render_diff` design deferred until the core is done. If built, rendering runs in a separate pod with no tokens and no egress, fed base + head trees by pr-bridge; never inside pr-bridge. First to cut (Q15) | Keeps pr-bridge (the token holder) from running render tools on untrusted input |

A1-A15 still await Boris's approval.

## 12. Open items and risks

| # | Item | Impact | Plan |
|---|---|---|---|
| 1 | Policies right after a WSL/node restart possibly fail open (18 Dec 18:37: internet reachable with default deny in place). Untested. | Networking proof | Test on day one after a WSL restart; if it reproduces, Calico or Cilium; until then demo after policies settle |
| 2 | smee webhook path not built, not tested | Requirement says webhook preferred | Build after polling works; polling remains the backstop |
| 3 | OpenRouter not tested | Grader without GPU | Q31 test last; until then "not tested" |
| 4 | kagent 0.10.7 on K8s 1.37 only spike-tested; Flux install of its charts untested | GitOps | First reconcile is the test (Q36) |
| 5 | 0.10.x is superseded, CVE-only, no EOL date | Longevity | Record upgrade path (Q34) |
| 6 | Model may pick wrong lines; small GPUs may not fit qwen3.8:27b | Review quality | Body-only fallback keeps the review valid; README model guidance |
| 7 | Roller (A1) and kustomize name references untested; controller behaviour on template change unknown (S03 [4] patched the running pod in place) | Full rollout requirement | Day-one test with an image change and a ConfigMap-name change; record what the controller does |
| 8 | Envoy Gateway, Gateway API, Flux, SOPS, age: versions unpinned, nothing spiked | Bootstrap time | Pin on day one; keep the NodePort 30080 mapping |
| 9 | Digest pinning after `ctr import` not proven (spikes used local names or tags) | "versions pinned" | Section 10.2 |
| 10 | Bootstrap on plain Linux, Ollama relay on Linux hosts: never run | 20-minute promise | Ask for one Linux dry run if a machine is available |
| 11 | DNS and Service readiness lag after restarts (S01, S05 rounds 1-3) | Flaky demos | Every script waits and retries reachable checks only |
| 12 | LiteLLM image user not verified non-root | Hardening | Check `id -u`; set `runAsNonRoot` if it works |
| 13 | First A2A turn on a fresh pod took 151-183 s in S03, cause unknown | Demo timing | Warm up before the live demo |
| 14 | Bonus `render_diff` | Time | Design deferred (A15); build last; first to cut (Q15) |
| 15 | PAT expires 27 Dec 11:44 UTC (token check 13:49) | Grading after the deadline | Graders bring their own PAT; Boris renews if needed |
| 16 | Relay forced only for Agent type BYO. Agent type BYO has no runtimeClassName (S04b [3]); kagent 0.10.7 also ships a `SandboxAgent` CRD whose controller RBAC covers `agents.x-k8s.io` sandboxes; not examined yet (CRD text says 'on Agent Substrate', values say Substrate unsupported on 0.10.x). Pending Boris's decision on a 1-hour timebox. | Core architecture (relay pod, runc), agent runtime argument | Boris decides: 1-hour timebox before freezing the relay, or freeze and record SandboxAgent as unexamined |

## 13. Left to the builder

Deliberately not decided here:
- Exact file names inside the Flux tree, and how Kustomizations are split beyond the order crds -> controllers ->
  platform -> apps.
- Envoy Gateway resource details (EnvoyProxy for NodePort 30080, GatewayClass names) and the UI's backend paths.
- Roller form: CronJob or a tiny loop Deployment; image and language.
- Pod labels in NetworkPolicies, and how the kube API endpoint is expressed.
- smee client image and its pinning; webhook HMAC code in pr-bridge.
- Whether the plugin's `loaded.json` marker and the relay's verbose logging stay.
- Script internals, retry counts and timeouts, as long as every wait has a timeout.
- Wording of README, walkthrough and decision record within the contents listed in section 10.
- Test layout: port the spike self-tests (plugin 17 checks, bridge 22 checks, relay 13 checks) as unit tests.

## 14. Build order (suggested)

Small and working first. Commit after each green step; keep the history real.

1. **Sun 20 / Mon 21 morning — skeleton:** repo tree, pinned versions, bootstrap (kind + gVisor + relay + Flux),
   SOPS + age, Flux installing agent-sandbox, kagent-crds, kagent 0.10.7 and the RuntimeClass. Check: all
   Kustomizations Ready on a fresh cluster.
2. **Mon 21 — port spike 05:** LiteLLM, Hermes Sandbox with plugin and config generators, relay Agent, pr-bridge
   polling. Check: sample PR gets one COMMENT review through kagent. Then the roller, and a pod-delete run.
3. **Mon 21 evening / Tue 22 — networking:** default deny + allows, Envoy Gateway entry, `check-network.sh`,
   then the WSL restart test (open item 1).
4. **Tue 22 — docs and demo:** README, decision record, walkthrough with real output, teardown, a clean-machine run
   from the README alone.
5. **Tue 22 / Wed 23 — webhook:** smee + HMAC, polling stays.
6. **Then — OpenRouter smoke test** (Q31, Boris enters the key).
7. **Last — bonus `render_diff`**, only if everything above is green; design it then (A15); cut first.
8. **Hand-in:** `cleanup-github.sh --close` for `spike05/*` (Q38), final walkthrough, tag.

## 15. Limits and history (detail)

Moved here from the decision record (22-23 Dec) so that [decisions.md](decisions.md) fits one page. Nothing was dropped.

### 15.1 Did not work first time (full list)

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

### 15.2 Limits (full list)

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

### 15.3 Next (full list)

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
