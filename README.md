# hermes-reviewer

An AI pull-request reviewer that runs on a local Kubernetes cluster. Flux reconciles this repository into a kind
cluster. The [Hermes](https://github.com/NousResearch/hermes-agent) agent runs in an agent-sandbox Sandbox under
gVisor, is invoked through kagent, and posts exactly one advisory COMMENT review per commit on every open pull request
(except drafts and PRs labelled `no-check`). A review still arrives, once, if the agent pod is deleted in the middle of it.

Example review: [PR #4](https://github.com/ZliaShnur/hermes-reviewer/pull/4).

- How it works in detail: [docs/architecture.md](docs/architecture.md)
- Decision record (choices, rejected options, limits, next steps): [docs/decisions.md](docs/decisions.md)
- Real terminal output of a run from a fresh clone: [docs/walkthrough.md](docs/walkthrough.md)
- Pinned versions and digests: [versions.md](versions.md)
- What the agent looks for in a diff: [REVIEW_GUIDE.md](REVIEW_GUIDE.md)

## How it works

```mermaid
flowchart LR
  you([You<br/>127.0.0.1:18080]) --> envoy[Envoy Gateway]
  subgraph kagent[kagent]
    ctrl[kagent controller<br/>+ UI]
    relay[agent hermes-review<br/>relay pod]
  end
  subgraph hr[hermes-review]
    hermes[Hermes in a Sandbox<br/>gVisor, non-root<br/>pr-review plugin]
    pvc[(PVC<br/>run journal,<br/>memory, conversations)]
  end
  subgraph llm[llm-gateway]
    litellm[LiteLLM<br/>alias reviewer]
  end
  subgraph rv[review]
    bridge[pr-bridge<br/>polls PRs, posts reviews]
  end
  model[(Model server<br/>Ollama on the host)]
  gh[(GitHub)]
  envoy --> ctrl
  bridge -- task --> ctrl --> relay --> hermes
  hermes --- pvc
  hermes -- model calls --> litellm --> model
  hermes -- collect / publish --> bridge
  bridge <--> gh
```

- **pr-bridge** polls the open PRs every 60 s. For each head commit without a review it sends ONE task to the agent
  through kagent. It is the only component that talks to GitHub and holds the token; it posts COMMENT reviews only.
- **Hermes** does the work with its `pr-review` plugin in three recorded steps: collect the diff, review it against
  [REVIEW_GUIDE.md](REVIEW_GUIDE.md), publish. Each step is written to a journal on the PVC.
- **LiteLLM** gives the agent one model alias, `reviewer`. Changing the model provider is one file.
- **Interruption-safe:** a hidden marker in every review makes posting exactly-once per commit; a new pod reads the
  journal and continues from the last finished step.

```mermaid
sequenceDiagram
  participant GH as GitHub
  participant B as pr-bridge
  participant K as kagent
  participant H as Hermes
  participant J as Journal (PVC)
  B->>GH: list open PRs (skip drafts and no-check)
  B->>GH: does the head commit have a review with our marker?
  B->>K: no: send one review task
  K->>H: review PR n at commit sha
  H->>B: collect (diff with line numbers)
  H->>J: collected
  H->>H: review by REVIEW_GUIDE.md (model via LiteLLM)
  H->>J: reviewed
  H->>B: publish
  B->>GH: marker check, then one COMMENT review
  H->>J: published
```

## What you need

1. **A Linux host with Docker** (or WSL2, see [Running on WSL2](#running-on-wsl2)), with systemd, `bash`, `curl`,
   `jq`, `python3`, about 30 GB of free disk, and root in that host (bootstrap installs gVisor and a systemd unit).
2. **A model server.** By default LiteLLM calls Ollama on the host through a relay at `172.30.0.1:11435`
   (bootstrap installs it). The default model is `qwen3.8:27b` (`ollama pull qwen3.8:27b`). To use another model,
   change `model:` in [apps/llm-gateway/litellm-config.yaml](apps/llm-gateway/litellm-config.yaml); it must support
   tool calling and a 64K context. An OpenRouter example is in the same file (commented out).
3. **A fork of this repository** and **three fine-grained GitHub tokens**, each limited to your fork and each in its
   own file (the scripts read the files at run time; never put a token on a command line):

   | Token | Permissions | Used by |
   |---|---|---|
   | **pr-bridge**: reads PRs, posts reviews | Pull requests: Read and write; Contents: Read; Metadata: Read | `bootstrap.sh --pat-file` (encrypted into `secrets/github-pat.sops.yaml`, mounted only into pr-bridge) |
   | **sample-PR**: opens and updates sample PRs | Contents: Read and write; Pull requests: Read and write | `open-sample-pr.sh --pat-file`, `label-pr.sh`, `verify.sh` (`HR_PAT_FILE`) |
   | **push**: pushes your changes | Contents: Read and write | `git push` (or your own git credentials) |

   The pr-bridge token cannot push to the repository. `scripts/secret-scan.sh` checks every push for the values of
   the token files listed in `HR_PAT_FILES`.

## Run it

About 20 minutes on a prepared host, plus image and model downloads. Run everything from the repo root.

1. **Fork** this repository and clone your fork.
2. **Prefetch** everything the cluster needs (resumable; re-run until every line is PASS):
   `HR_CACHE=/path/to/cache bash scripts/prefetch.sh`. Nothing is pulled from the internet at reconcile time.
3. **Bootstrap**: `bash scripts/bootstrap.sh --repo you/hermes-reviewer --pat-file /path/to/pr-bridge-token.txt`
   (options: `--gvisor-platform ptrace|systrap`, `--until cluster|flux`, `--only PHASE`).
   Phases: prereq, gvisor, network, cluster, relay, registry, build, images, secrets, flux, wait.
4. **Commit and push** what bootstrap wrote for your fork (`secrets/`, `.sops.yaml`, `clusters/`). Then wait until
   `flux get kustomizations` shows every Kustomization Ready (`policies` is last, see [Flux order](#flux-order)).
5. **Trigger a review**: `bash scripts/open-sample-pr.sh --repo you/hermes-reviewer --pat-file /path/to/sample-pr-token.txt`
   opens a PR with known problems (prints `PR_NUMBER= HEAD_SHA= BRANCH= PR_URL=`). One COMMENT review appears within
   a few minutes. `--second-commit N` adds a commit to PR N.
6. **Verify end to end**: `HR_PAT_FILE=/path/to/sample-pr-token.txt bash scripts/verify.sh`. It opens its own sample
   PR, waits for one review, pushes a second commit, deletes the agent pod mid-run and checks that the review still
   arrives exactly once per commit and earlier runs are still listed. `--stage N --keep-pr N` re-runs one stage.
   `--stage 7` checks the `no-check` opt-out; `--stage 8` runs `scripts/check-durability.sh` (pod delete mid-run,
   rollout from Git, cordon + drain; checks run history, conversation history and the memory store after each);
   it also needs `HR_COMMIT_PUSH=<a script that commits and pushes main>` (it pushes one rollout commit).
7. **Network rules**: `bash scripts/check-network.sh` shows the allowed connections open and the others blocked.
8. **Entry point**: `bash scripts/check-entry.sh` checks there is one entry on 127.0.0.1 and nothing routes to
   Hermes, pr-bridge or LiteLLM.
9. **Restart / roll out Hermes**: `bash scripts/restart-hermes.sh` (recreates the Sandbox; same PVC, journal kept).
10. **Tear down**: `bash scripts/teardown.sh --dry-run`, then `bash scripts/teardown.sh`. Removes the cluster, the
    registry container and the relay unit; keeps the cache, the age key and everything on GitHub.

Every script prints PASS / FAIL / INFO lines and a SUMMARY line, and writes them to `out/<name>-results.txt`
(`out/` is not in Git). `.githooks/pre-push` runs `scripts/secret-scan.sh`.

The sample PR contains a deliberately fake password (`ADMIN_PASSWORD` in `samples/user_lookup.py`) as a planted
problem for the reviewer to find. It is not a real secret.

## Which PRs get a review

The head commit of every open PR is reviewed once. Skipped:
- PRs labelled **`no-check`** (env `SKIP_LABEL`, case-insensitive). Remove the label to get the current head reviewed
  once; commits pushed while the label was set are not reviewed. If an empty `SKIP_LABEL` is configured, pr-bridge
  refuses to poll.
- **Draft** PRs, until they are marked ready for review.

## Entry point

`http://127.0.0.1:18080` -> kind node port 30080 -> Envoy Gateway. `/` is the kagent UI, `/api/a2a/` the kagent A2A
API. Bound to 127.0.0.1 only, without authentication (see [docs/decisions.md](docs/decisions.md), Limits). Hermes,
pr-bridge and LiteLLM have no route.

## How secrets reach the cluster

```mermaid
flowchart LR
  tok[token file<br/>on your host] --> bs[bootstrap.sh]
  bs -- age public key --> enc[secrets/*.sops.yaml<br/>encrypted, in Git]
  bs -- age private key --> sk[Secret flux-system/sops-age]
  enc --> kc[Flux kustomize-controller]
  sk --> kc
  kc --> sec[Kubernetes Secret] -- mounted as a file --> pb[pr-bridge]
```

The age key stays on your host (`/var/lib/hermes-reviewer/age.agekey`, mode 0600) and in `flux-system/sops-age`;
it is never in Git. Tokens never appear on a command line or in a log.

## Flux order

```mermaid
flowchart LR
  crds --> infra & secrets
  crds & secrets --> llm[app-llm-gateway]
  infra & secrets --> hermes[app-hermes] --> agents[app-kagent-agents] --> review[app-review] --> policies
  infra --> entry
```

Each Kustomization waits only for its `dependsOn`, so `entry` is often Ready before the apps.

## Running on WSL2

- gVisor uses platform **ptrace**: `systrap` fails on WSL2 with "out of memory".
- WSL mirrored networking shares ports with Windows, so the model relay listens on **11435** (Windows Ollama uses
  11434) and the entry uses **18080**. The relay is the systemd unit `hermes-ollama-relay.service`
  (`172.30.0.1:11435` -> `127.0.0.1:11434`).
- After a WSL restart the kind node is stopped. Every script starts it first and waits for the API and DNS.

## Repo layout

```
apps/            llm-gateway (LiteLLM), hermes (Sandbox + plugin), kagent-agents (agent), review (pr-bridge)
bootstrap/       kind config, gVisor config, relay unit, images.lock / charts.lock / tools.lock
clusters/local/  Flux entry point: one Kustomization per layer
docs/            architecture.md, decisions.md, walkthrough.md
images/          relay and pr-bridge sources
infrastructure/  crds, controllers (agent-sandbox, kagent, Envoy Gateway), policies, entry
scripts/         prefetch, bootstrap, open-sample-pr, label-pr, verify, check-durability, check-network,
                 check-entry, restart-hermes, teardown, secret-scan; lib/
secrets/         SOPS-encrypted Secrets
tests/           cluster checks (check-*.sh)
versions.md      every pinned version and digest
```
