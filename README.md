# hermes-reviewer

A local Kubernetes PR reviewer. Flux reconciles this repo's `main` branch into a kind cluster `hermes`. In the cluster,
Hermes runs in an agent-sandbox Sandbox under gVisor, is reached only through kagent, and posts exactly one advisory
COMMENT review per commit on every open pull request
(except drafts and PRs labelled `no-check`, see below). The review survives a pod delete mid-run (run journal on a PVC).

- Design: [docs/design.md](docs/design.md). Decision record (choices, limits, next): [docs/decisions.md](docs/decisions.md).
- Real terminal output from the build: [docs/walkthrough.md](docs/walkthrough.md). Pinned versions: [versions.md](versions.md).
- What the model is told to look for in a diff: [REVIEW_GUIDE.md](REVIEW_GUIDE.md).

## What you supply

1. **A model path.**
   - Tested: a GPU with **Ollama** on the host and a tool-calling model with a 64K context.
     We ran `qwen3.8:27b` on 2x RTX 3090. The cluster reaches it through the host relay `172.30.0.1:11435`.
   - OpenRouter: **NOT TESTED**. A commented config example is in `apps/llm-gateway/litellm-config.yaml`
     (uncomment it, add `OPENROUTER_API_KEY` to the `litellm-keys` Secret, restart LiteLLM).
2. **GitHub inputs: three fine-grained PATs**, each limited to your fork, each in its own file (never on a command
   line; scripts read the file at run time through a 0600 header file):

   | Token | Permissions (by name) | Used by |
   |---|---|---|
   | **pr-bridge** (reads PRs, posts the COMMENT review) | Pull requests: Read and write; Contents: Read; Metadata: Read | `bootstrap.sh --pat-file` (encrypted into `secrets/github-pat.sops.yaml`, mounted only into pr-bridge); `tests/check-flux.sh` |
   | **sample-PR** (opens and updates sample PRs) | Contents: Read and write; Pull requests: Read and write | `open-sample-pr.sh --pat-file`; `verify.sh` (`HR_PAT_FILE`) |
   | **push** (pushes `secrets/`, `clusters/` and tags) | Contents: Read and write | `git push` (or your own git credentials) |

   The pr-bridge token cannot push: a write probe with it returns 403. `scripts/secret-scan.sh` checks every push
   for the values of all token files (`HR_PAT_FILES`).
3. **A Linux host with Docker** (we used WSL2 on Windows, see below), `bash`, `curl`, `jq`, `python3`, about 30 GB free disk.

## The README path (measured: about 21 minutes)

Measured on 23 Dec 2026 from a real `teardown.sh` and a fresh clone (WSL2, warm prefetch cache): teardown to a working
cluster with all Flux Kustomizations Ready = 386 s (about 6.5 min); steps 1-10 including the full `verify.sh` (764 s)
= 1231 s (20.5 min). A cold prefetch adds your download time.

Run everything from the repo root, as root in the Linux distro (bootstrap installs gVisor and a systemd unit).

1. **Fork** `ZliaShnur/hermes-reviewer` and clone your fork.
2. **Prefetch** (slow network: run this first, it is resumable and idempotent; re-run it until it is all PASS):
   `HR_CACHE=/path/to/cache bash scripts/prefetch.sh`. Every image, chart and tool comes from this cache;
   nothing is pulled from the internet at reconcile time.
3. **Bootstrap**: `bash scripts/bootstrap.sh --repo you/hermes-reviewer --pat-file /path/to/pr-bridge-pat.txt`
   (options: `--gvisor-platform ptrace|systrap`, `--until cluster|flux`, `--only PHASE`).
   Phases: prereq, gvisor, network, cluster, relay, registry, build, images, secrets, flux, wait.
   Results in `out/bootstrap-results.txt`.
4. **Commit and push** what bootstrap rewrote for your fork: `secrets/`, `.sops.yaml`, `clusters/`.
   Then wait for Flux (`flux get kustomizations`, all Ready; `policies` comes last, see Flux order).
5. **Open a sample PR**: `bash scripts/open-sample-pr.sh --repo you/hermes-reviewer --pat-file /path/to/sample-pr-pat.txt`
   (prints `PR_NUMBER= HEAD_SHA= BRANCH= PR_URL=`; `--second-commit N` adds a commit to PR N).
6. **Verify end to end**: `HR_PAT_FILE=/path/to/sample-pr-pat.txt bash scripts/verify.sh` (opens its own sample PR, waits for ONE COMMENT review, then
   pushes a second commit, deletes pod `hermes-review/hermes-r` mid-run and checks it resumes and still posts one
   review per commit). `--stage N --keep-pr N` re-runs one stage on an existing sample PR.
   `--stage 7` checks the `no-check` opt-out (`scripts/label-pr.sh` creates, adds and removes the label);
   `--stage 8` runs `scripts/check-durability.sh` (pod delete mid-run, Git rollout, cordon + drain; ~20 min, writes to GitHub).
7. **Network policies**: `bash scripts/check-network.sh` (default deny, each allowed path open, each other path blocked).
8. **Entry point**: `bash scripts/check-entry.sh` (one entry on 127.0.0.1 only, nothing routes to Hermes,
   pr-bridge or LiteLLM, not reachable on the LAN address).
9. **Restart Hermes** the documented way: `bash scripts/restart-hermes.sh` (deletes the Sandbox, Flux recreates it,
   same PVC UID, the run journal survives).
10. **Tear down**: `bash scripts/teardown.sh --dry-run`, then `bash scripts/teardown.sh`. Removes the kind cluster,
    the registry container and the relay unit; keeps the cache, the age key and everything on GitHub.

Before any push, `scripts/secret-scan.sh` runs (also as `.githooks/pre-push`) and refuses tokens, keys and private paths.
Every script writes `out/<name>-results.txt` (PASS/FAIL/INFO/STOP lines); `out/` is not in Git.

## Which PRs get a review

pr-bridge polls the open PRs every 60 s and reviews the head commit of each one, once (a marker in the review
makes it exactly-once across restarts and review pages). Skipped:
- PRs with the label **`no-check`** (env `SKIP_LABEL`, case-insensitive). To opt out, add the label before the
  next poll. Remove it to get the current head reviewed once; commits pushed while the label was set are not
  reviewed. A label added while a review is running lets that one review finish, later commits are skipped.
- **Draft** PRs, until they are marked ready for review (then the current head is reviewed).
- Heads on `spike05/` (old spike branches; `scripts/cleanup-github.sh` deleted them, which closed PRs #1-#3).
An empty `SKIP_LABEL` makes pr-bridge refuse to poll (fail closed), so a bad config never reviews silently.

## Entry point

`http://127.0.0.1:18080` -> kind node port 30080 -> Envoy Gateway (`kagent/hermes-entry`).
`/` is the kagent UI, `/api/a2a/` the kagent A2A API. No auth, bound to 127.0.0.1 only. Hermes, pr-bridge and
LiteLLM have no route.

## WSL notes

- gVisor runs with platform **ptrace**: `systrap` fails on WSL2 with "creating process: out of memory".
- WSL mirrored networking shares ports with Windows. So the model relay listens on **11435** (Windows Ollama holds
  11434) and the entry uses **18080** (8080 is taken). The relay is the systemd unit `hermes-ollama-relay.service`:
  socat `172.30.0.1:11435` -> `127.0.0.1:11434`.
- After a WSL VM restart the kind node is stopped. Every script starts it first (`hr_up` in `scripts/lib/common.sh`)
  and waits for the API, CoreDNS and Service DNS.

## How secrets reach the cluster

`bootstrap.sh` creates an age key locally (`/var/lib/hermes-reviewer/age.agekey`, 0600, never in Git), writes the public
recipient into `.sops.yaml`, and encrypts every Secret into `secrets/*.sops.yaml` (only `data`/`stringData` values).
It puts the private key into the Secret `flux-system/sops-age`. Flux's kustomize-controller decrypts `secrets/` with it
at apply time. Tokens are never passed on a command line or written to logs.

## Flux order

`flux-system` (root, `./clusters/local`) -> `crds` -> `infra` and `secrets` -> `app-llm-gateway` (crds, secrets),
`app-hermes` (infra, secrets) -> `app-kagent-agents` -> `app-review` -> `policies`. Each layer waits only for its
`dependsOn`. `entry` waits only for `infra`, so it is often Ready before the apps (it routes only to kagent, on 127.0.0.1).

## Repo layout

```
apps/            llm-gateway (LiteLLM), hermes (Sandbox + plugin), kagent-agents (BYO agent), review (pr-bridge)
bootstrap/       kind config, gVisor config, relay unit, images.lock / charts.lock / tools.lock
clusters/local/  Flux entry point: one Kustomization per layer
docs/            design.md, decisions.md, walkthrough.md
images/          relay and pr-bridge image sources (python:3.13-alpine)
infrastructure/  crds, controllers (agent-sandbox, kagent, Envoy Gateway), policies, entry
scripts/         prefetch, bootstrap, open-sample-pr, verify, check-network, check-entry, restart-hermes, teardown,
                 secret-scan, label-pr, check-durability, cleanup-github; lib/ (common.sh, gh.sh, incluster.sh, fetch-oci.py)
secrets/         SOPS-encrypted Secrets (*.sops.yaml)
tests/           build checks (check-*.sh)
versions.md      every pinned version and digest
```
