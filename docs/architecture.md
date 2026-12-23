# Architecture

This page explains how hermes-reviewer works. To run it, see the [README](../README.md). Why it is built this way:
[decisions.md](decisions.md).

## Components

```mermaid
flowchart LR
  you([You<br/>127.0.0.1:18080]) --> envoy
  subgraph egs[envoy-gateway-system]
    envoy[Envoy proxy<br/>Gateway hermes-entry]
  end
  subgraph kagent[kagent]
    ctrl[kagent controller :8083<br/>+ UI :8080 + Postgres]
    relay[agent hermes-review<br/>relay pod :8080]
  end
  subgraph hr[hermes-review]
    hermes[Sandbox hermes-r<br/>Hermes gateway, A2A :9900<br/>pr-review plugin]
    pvc[(PVC data<br/>/opt/data)]
  end
  subgraph llm[llm-gateway]
    litellm[LiteLLM :4000<br/>alias reviewer]
  end
  subgraph rv[review]
    bridge[pr-bridge :8080]
  end
  model[(Model server on the host<br/>relay 172.30.0.1:11435)]
  gh[(api.github.com)]
  envoy --> ctrl
  bridge -- A2A task --> ctrl --> relay -- A2A --> hermes
  hermes --- pvc
  hermes --> litellm --> model
  hermes -- /collect /publish --> bridge
  bridge --> gh
```

| Component | Namespace | Role |
|---|---|---|
| Envoy Gateway | envoy-gateway-system | The one entry point. Routes `/` to the kagent UI and `/api/a2a/` to the kagent A2A API. |
| kagent controller, UI, Postgres | kagent | Where the agent is declared and invoked (A2A). |
| Agent `hermes-review` (relay pod) | kagent | kagent's agent object. Forwards each A2A call to Hermes and translates A2A 0.3 to 1.0. |
| Sandbox `hermes-r` | hermes-review | Hermes under gVisor, non-root, no Kubernetes API token. State on the PVC `data`, kept when the Sandbox is deleted. |
| LiteLLM | llm-gateway | One model alias, `reviewer`, for Hermes. |
| pr-bridge | review | Polls PRs, sends tasks, serves `/collect` and `/publish` to Hermes. The only GitHub client. |
| Flux | flux-system | Reconciles everything above from this repository. |

## The review workflow

Hermes runs the workflow with its `pr-review` plugin. Every step is written to a journal file per
(repo, PR, commit) on the PVC, so each step leaves a record.

```mermaid
stateDiagram-v2
  [*] --> collected: pr_review_collect<br/>(diff with line numbers from pr-bridge)
  collected --> reviewed: pr_review_save_review<br/>(summary + findings: file, line, severity, fix)
  reviewed --> published: pr_review_publish<br/>(pr-bridge posts one COMMENT review)
  published --> [*]
```

- **Exactly once per commit.** Every review carries a hidden marker for its commit. pr-bridge checks all review pages
  for it before it posts, and never retries a POST: after a timeout the next attempt's marker check decides.
- **Interruption.** If the pod is deleted mid-run, pr-bridge sends the task again after a back-off. The new pod finds
  the journal record, takes over its lease and continues from the last finished step. `pr_review_list_runs` lists
  every earlier run from the journal.
- **Advisory only.** pr-bridge forces the review event to COMMENT; it never approves, merges or pushes.
- **Untrusted input.** PR content is passed to the model as data; [REVIEW_GUIDE.md](../REVIEW_GUIDE.md) tells it to
  ignore instructions in it. A2A sessions get only the pr_review tools: no terminal, files, web or code execution.

## Network rules

Every app namespace has a default-deny policy; each allowed path has its own rule. `scripts/check-network.sh` proves
the solid edges open and the dashed ones blocked.

```mermaid
flowchart LR
  hermes[Hermes] --> litellm[LiteLLM :4000]
  hermes --> bridge[pr-bridge :8080]
  envoy[entry Envoy pods] --> kctl[kagent controller :8083 / UI :8080]
  relay[kagent relay] --> hermes9900[Hermes A2A :9900]
  hermes -. blocked .-> ghapi[api.github.com :443]
  hermes -. blocked .-> kapi[Kubernetes API]
  hermes -. blocked .-> b9999[pr-bridge, other ports]
  bridge -. blocked .-> hermes9900
  other[pod in default ns] -. blocked .-> hermes9900
  egs[other pod in envoy-gateway-system] -. blocked .-> kctl
```

pr-bridge also reaches api.github.com and the kagent controller; LiteLLM reaches the model relay on the host.

## Least privilege

| Workload | Runs as | Kubernetes API token | Notes |
|---|---|---|---|
| Hermes | uid 10000, gVisor, no privilege escalation, no capabilities | none | only pr_review tools over A2A |
| LiteLLM | uid 1000, no capabilities | none | stateless; master key, see Limits |
| pr-bridge | uid 65532, read-only root fs | none | only GitHub writer; fine-grained token, PR write, Contents read |
| kagent relay | uid 65532, hardened | none (own ServiceAccount) | |
| kagent UI, Postgres | non-root | none | |
| kagent controller, Flux, Envoy Gateway, agent-sandbox controller | upstream defaults, hardened where the chart allows | needed | cluster-wide roles from upstream, see decisions.md Limits |

## Secrets

`bootstrap.sh` creates an age key on the host, encrypts every Secret into `secrets/*.sops.yaml` (only the values) and
stores the private key as `flux-system/sops-age`. Flux's kustomize-controller decrypts at apply time. Tokens are
mounted as files, never put in environment variables, command lines or logs. See the diagram in the README.

## Persistence and rollout

The PVC `data` (kept when the Sandbox is deleted) holds the run journal, Hermes' conversations and its memory store.
`scripts/check-durability.sh` checks all three after a pod delete mid-run, after a rollout from Git
(Flux applies the change, `restart-hermes.sh` recreates the pod) and after a cordon + drain of the node.

## Flux order

`crds` -> `infra` and `secrets` -> `app-llm-gateway` (after `crds` + `secrets`), `app-hermes` (after `infra` +
`secrets`) -> `app-kagent-agents` -> `app-review` -> `policies`; `entry` after `infra`. Network policies come last so every app is up before default-deny applies.
