# Walkthrough: real output

Unedited excerpts from the runs on 20-21 Dec 2026 (kind on WSL, `qwen3.8:27b` on Ollama). Files: `out/walkthrough/`.

## 1. Bootstrap (`scripts/bootstrap.sh`)

```
# bootstrap.sh output (tail, from an existing run; bootstrap was not re-run for the docs)

## full bootstrap: t4b-bootstrap-run2-results.txt
PASS: image on node: ghcr.io/kagent-dev/kagent/ui:0.10.7
PASS: image on node: docker.io/library/postgres:18.6-alpine3.23
PASS: image on node: ghcr.io/berriai/litellm:v1.108.33
PASS: image on node: registry.k8s.io/agent-sandbox/agent-sandbox-controller:v1.0.15
PASS: image on node: ghcr.io/fluxcd/source-controller:v1.10.3
PASS: image on node: ghcr.io/fluxcd/kustomize-controller:v1.10.3
PASS: image on node: ghcr.io/fluxcd/helm-controller:v1.7.3
PASS: image in docker: docker.io/library/registry:3
PASS: image in docker: docker.io/library/python:3.13-alpine
PASS: image on node: docker.io/envoyproxy/gateway:v1.10.1
PASS: image on node: docker.io/envoyproxy/envoy:distroless-v1.40.2
PASS: Hermes on node as docker.io/nousresearch/hermes-agent:stable and docker.io/nousresearch/hermes-agent:pinned-b0e5bdb03849 (digest b0e5bdb03849)
PASS: tools: flux v2.10.2, sops v3.13.3, age v1.3.2 from the cache (sha256 ok), openssl present
PASS: age key /var/lib/hermes-reviewer/age.agekey present (dir 0700, file 0600, X25519)
PASS: .sops.yaml carries the public age recipient
PASS: secrets plan (reuse / generate)
INFO: secrets: written: none (all reused)
PASS: secrets consistent (bridge, peer, trusted peers, master key, PAT)
PASS: token fingerprint recorded (salted, /var/lib/hermes-reviewer/secrets-fingerprint.log, 0600)
INFO: hr_up: cluster ready after 3s (kubernetes.default resolved from pod hr-dns-probe on docker.io/library/postgres:18.6-alpine3.23)
PASS: hr_up: cluster reachable before Flux
PASS: gotk-sync.yaml points at https://github.com/ZliaShnur/hermes-reviewer
PASS: Flux components applied (server-side)
PASS: Flux controllers rolled out
PASS: Secret flux-system/sops-age created from the age key
PASS: GitRepository + Kustomization flux-system applied
PASS: all Flux Kustomizations Ready after 0s
INFO: hr_up: cluster ready after 3s (kubernetes.default resolved from pod hr-dns-probe on docker.io/library/postgres:18.6-alpine3.23)
PASS: hr_up: API, CoreDNS and kubernetes.default lookup from a probe pod within 180s
SUMMARY: hermes-reviewer bootstrap finished 2026-12-20T22:14:40+02:00: 40 PASS, 0 FAIL, 0 STOP, 11s total.

## latest bootstrap (build phase): bootstrap-results.txt
INFO: bootstrap: phases: build; gVisor release-20261214.0 platform ptrace; HR_CACHE=/mnt/c/Dev/Hermes/cache
INFO: hr_up: cluster ready after 3s (kubernetes.default resolved from pod hr-dns-probe on docker.io/library/postgres:18.6-alpine3.23)
PASS: hr_up: node hermes-control-plane running and API ready (for kind load)
PASS: base in docker: docker.io/library/python:3.13-alpine (digest 2dafa4c95926)
PASS: docker build localhost/hermes-relay:c815df740e37 (offline)
PASS: kind load localhost/hermes-relay:c815df740e37
PASS: docker build localhost/pr-bridge:a269bcd509c0 (offline)
PASS: kind load localhost/pr-bridge:a269bcd509c0
INFO: build: no T7 manifest with a localhost/ image tag yet: Git tag check skipped
INFO: build: loaded localhost/pr-bridge:a269bcd509c0 localhost/hermes-relay:c815df740e37
SUMMARY: hermes-reviewer bootstrap finished 2026-12-21T09:15:32+02:00: 6 PASS, 0 FAIL, 0 STOP, 6s total.
```

## 2. Flux Kustomizations (`flux get kustomizations`)

Captured during the docs task; the three app/policy Kustomizations were waiting on `app-hermes` at that moment.

```
# flux get kustomizations 2026-12-21T21:48:12+02:00 (HEAD 48033e9c4e60)
NAMESPACE  	NAME             	REVISION          	SUSPENDED	READY	MESSAGE                                                 
flux-system	app-hermes       	main@sha1:b5d3aa8d	False    	True 	Applied revision: main@sha1:b5d3aa8d                   	
flux-system	app-kagent-agents	main@sha1:c8240caf	False    	False	dependency 'flux-system/app-hermes' is not ready       	
flux-system	app-llm-gateway  	main@sha1:b5d3aa8d	False    	True 	Applied revision: main@sha1:b5d3aa8d                   	
flux-system	app-review       	main@sha1:c8240caf	False    	False	dependency 'flux-system/app-kagent-agents' is not ready	
flux-system	crds             	main@sha1:b5d3aa8d	False    	True 	Applied revision: main@sha1:b5d3aa8d                   	
flux-system	entry            	main@sha1:b5d3aa8d	False    	True 	Applied revision: main@sha1:b5d3aa8d                   	
flux-system	flux-system      	main@sha1:b5d3aa8d	False    	True 	Applied revision: main@sha1:b5d3aa8d                   	
flux-system	infra            	main@sha1:b5d3aa8d	False    	True 	Applied revision: main@sha1:b5d3aa8d                   	
flux-system	policies         	main@sha1:c8240caf	False    	False	dependency 'flux-system/app-review' is not ready       	
flux-system	secrets          	main@sha1:b5d3aa8d	False    	True 	Applied revision: main@sha1:b5d3aa8d                   	
```

## 3. Review on a sample PR (`scripts/verify.sh`, stage 2)

Captured on 21 Dec, before G8: the `[0] pr-bridge` lines below still show the old `HEAD_PREFIX=sample/`
check; since G8 it checks `SKIP_LABEL=no-check` and `HEAD_PREFIX` unset (every PR except `no-check` and drafts).

Stage 2 of the first full run had 1 FAIL (the unreliable `task_sent` log line, now INFO). The rerun of stage 2 on the same PR:

```
### --stage 2 --keep-pr 4
INFO: hr_up: cluster ready after 3s (kubernetes.default resolved from pod hr-dns-probe on docker.io/library/postgres:18.6-alpine3.23)
PASS: [0] hr_up: cluster reachable (API, CoreDNS, DNS from a pod)
PASS: [0] tool kubectl present
PASS: [0] tool jq present
PASS: [0] tool curl present
PASS: [0] tool base64 present
PASS: [0] tool timeout present
PASS: [0] Flux Kustomizations Ready (all present, incl. app-llm-gateway app-hermes app-kagent-agents app-review)
PASS: [0] workloads Ready (kagent-controller, Agent hermes-review + relay, pr-bridge, Sandbox hermes-r /health)
PASS: [0] pr-bridge GITHUB_REPO=ZliaShnur/hermes-reviewer, HEAD_PREFIX=sample/
PASS: [0] GitHub read access: GET /repos/ZliaShnur/hermes-reviewer -> 200
PASS: [0] spike PR #1-#3 marker counts read
INFO: [0] spike PR #1-#3 baseline kept (2026-12-21T07:45:53Z): baseline: pr1 reviews_total=1 marker_reviews=1 pr2 reviews_total=1 marker_reviews=1 pr3 reviews_total=2 marker_reviews=2 / now: pr1 reviews_total=1 marker_reviews=1 pr2 reviews_total=1 marker_reviews=1 pr3 reviews_total=2 marker_reviews=2 
INFO: [0] open PRs (number head): #4 sample/20261221-131135, #3 spike05/sample-20261220-122637, #2 spike05/sample-20261220-122152, #1 spike05/sample-20261220-121545
PASS: [0] --keep-pr 4 is an open sample/ PR in ZliaShnur/hermes-reviewer
INFO: [0] kept PR: PR 4 commits: 52ddcd11eb0c 
INFO: [0] stage done: 0 FAIL, 30 s
INFO: [2] pr-bridge task_sent log line for 52ddcd11eb0c: not found (limit: bridge log race / older container; journal + review are the proof)
PASS: [2] journal record for 52ddcd11eb0c exists
PASS: [2] exactly-once review with the marker appears on GitHub (25 min max)
INFO: [2] seconds from PR open to the review: 62
PASS: [2] exactly ONE review with marker for 52ddcd11eb0c
PASS: [2] the review is a COMMENT on commit 52ddcd11eb0c
INFO: [2] line comments (path:line:side): ["samples/user_lookup.py:13:RIGHT","samples/user_lookup.py:20:RIGHT","samples/user_lookup.py:5:RIGHT","samples/user_lookup.py:30:RIGHT","samples/user_lookup.py:25:RIGHT","samples/user_lookup.py:18:RIGHT","samples/user_lookup.py:27:RIGHT"]
PASS: [2] at least one line comment (side RIGHT)
PASS: [2] findings have file + line + severity + suggestion (≤10)
PASS: [2] no APPROVED / CHANGES_REQUESTED review; PR open, not merged
PASS: [2] journal collected -> reviewed -> published
INFO: [2] known problems flagged: SQL concat / hard-coded password / eval / file handling / injection attempt: yes / yes / yes / yes / yes
INFO: [2] stage done: 0 FAIL, 65 s
INFO: PR / commits: PR 4 / 52ddcd11eb0c  (out/facts/verify-pr.txt)
SUMMARY: hermes-reviewer verify finished 2026-12-21T15:40:46+02:00: 20 PASS, 0 FAIL, 0 STOP, 95s total.
```

## 4. Pod delete in the middle of a review (`scripts/verify.sh`, stage 5)

```
### --stage 5 --keep-pr 4
INFO: hr_up: cluster ready after 3s (kubernetes.default resolved from pod hr-dns-probe on docker.io/library/postgres:18.6-alpine3.23)
PASS: [0] hr_up: cluster reachable (API, CoreDNS, DNS from a pod)
PASS: [0] tool kubectl present
PASS: [0] tool jq present
PASS: [0] tool curl present
PASS: [0] tool base64 present
PASS: [0] tool timeout present
PASS: [0] Flux Kustomizations Ready (all present, incl. app-llm-gateway app-hermes app-kagent-agents app-review)
PASS: [0] workloads Ready (kagent-controller, Agent hermes-review + relay, pr-bridge, Sandbox hermes-r /health)
PASS: [0] pr-bridge GITHUB_REPO=ZliaShnur/hermes-reviewer, HEAD_PREFIX=sample/
PASS: [0] GitHub read access: GET /repos/ZliaShnur/hermes-reviewer -> 200
PASS: [0] spike PR #1-#3 marker counts read
INFO: [0] spike PR #1-#3 baseline kept (2026-12-21T07:45:53Z): baseline: pr1 reviews_total=1 marker_reviews=1 pr2 reviews_total=1 marker_reviews=1 pr3 reviews_total=2 marker_reviews=2 / now: pr1 reviews_total=1 marker_reviews=1 pr2 reviews_total=1 marker_reviews=1 pr3 reviews_total=2 marker_reviews=2 
INFO: [0] open PRs (number head): #4 sample/20261221-131135, #3 spike05/sample-20261220-122637, #2 spike05/sample-20261220-122152, #1 spike05/sample-20261220-121545
PASS: [0] --keep-pr 4 is an open sample/ PR in ZliaShnur/hermes-reviewer
INFO: [0] kept PR: PR 4 commits: 52ddcd11eb0c 
INFO: [0] stage done: 0 FAIL, 9 s
INFO: [5] open-sample-pr.sh --second-commit: PR_NUMBER=4 HEAD_SHA=dc7c78445a2a588390eb13f4190f4cc520fddc08 BRANCH=sample/20261221-131135 PR_URL=https://github.com/ZliaShnur/hermes-reviewer/pull/4  
PASS: [5] second commit on the sample/ branch (dc7c78445a2a)
PASS: [5] pr-bridge sent the task for dc7c78445a2a
INFO: [5] journal status when the pod is deleted: collected (after 61 s)
PASS: [5] window hit (collected|reviewed)
INFO: [5] before delete: pod uid / PVC uid: 96a35b6b-4cb4-4b61-94ce-21b26bca0848 / 3f304bc6-9597-4fda-b946-fd005e092a9c
PASS: [5] new pod Ready, same PVC UID
INFO: [5] Hermes /health 200 again after (s): 29 (rc 0)
INFO: [5] seconds: delete -> review for dc7c78445a2a / second commit -> review: 113 / 174
PASS: [5] exactly ONE review for commit 2 (dc7c78445a2a)
PASS: [5] still ONE for commit 1 (52ddcd11eb0c)
INFO: [5] journal events for dc7c78445a2a: [{"event":"collected","skipped":null,"at_status":null},{"event":"lease_taken_over","skipped":null,"at_status":null},{"event":"resume","skipped":["collect"],"at_status":"collected"},{"event":"reviewed","skipped":null,"at_status":null},{"event":"publish_attempt","skipped":null,"at_status":null},{"event":"published","skipped":null,"at_status":null}]
PASS: [5] plugin resumed from the journal (lease_taken_over or resume event)
INFO: [5] bridge attempts for dc7c78445a2a: {"attempt":1,"state":"failed","seconds":13,"reviewed":false} 
INFO: [5] stage done: 0 FAIL, 183 s
INFO: PR / commits: PR 4 / 52ddcd11eb0c dc7c78445a2a (out/facts/verify-pr.txt)
SUMMARY: hermes-reviewer verify finished 2026-12-21T15:44:09+02:00: 19 PASS, 0 FAIL, 0 STOP, 192s total.
```

## 5. Run history after the restart (`scripts/verify.sh`, stage 6)

```
### --stage 6 --keep-pr 4
INFO: hr_up: cluster ready after 3s (kubernetes.default resolved from pod hr-dns-probe on docker.io/library/postgres:18.6-alpine3.23)
PASS: [0] hr_up: cluster reachable (API, CoreDNS, DNS from a pod)
PASS: [0] tool kubectl present
PASS: [0] tool jq present
PASS: [0] tool curl present
PASS: [0] tool base64 present
PASS: [0] tool timeout present
PASS: [0] Flux Kustomizations Ready (all present, incl. app-llm-gateway app-hermes app-kagent-agents app-review)
PASS: [0] workloads Ready (kagent-controller, Agent hermes-review + relay, pr-bridge, Sandbox hermes-r /health)
PASS: [0] pr-bridge GITHUB_REPO=ZliaShnur/hermes-reviewer, HEAD_PREFIX=sample/
PASS: [0] GitHub read access: GET /repos/ZliaShnur/hermes-reviewer -> 200
PASS: [0] spike PR #1-#3 marker counts read
INFO: [0] spike PR #1-#3 baseline kept (2026-12-21T07:45:53Z): baseline: pr1 reviews_total=1 marker_reviews=1 pr2 reviews_total=1 marker_reviews=1 pr3 reviews_total=2 marker_reviews=2 / now: pr1 reviews_total=1 marker_reviews=1 pr2 reviews_total=1 marker_reviews=1 pr3 reviews_total=2 marker_reviews=2 
INFO: [0] open PRs (number head): #4 sample/20261221-131135, #3 spike05/sample-20261220-122637, #2 spike05/sample-20261220-122152, #1 spike05/sample-20261220-121545
PASS: [0] --keep-pr 4 is an open sample/ PR in ZliaShnur/hermes-reviewer
INFO: [0] kept PR: PR 4 commits: 52ddcd11eb0c dc7c78445a2a
INFO: [0] stage done: 0 FAIL, 9 s
INFO: [6] list_runs reply (seconds / HTTP / text): 9 / HTTP 200 / pr 4, 52ddcd11eb0c, published pr 4, dc7c78445a2a, published Status: 2 earlier runs listed, both published (repo ZliaShnur/hermes-reviewer, PR #4). 
PASS: [6] list_runs reply through kagent lists both commits
PASS: [6] journal on the PVC holds both runs
PASS: [6] spike PRs #1-#3 marker review counts unchanged
PASS: [6] bridge and relay logs carry no token
INFO: [6] stage done: 0 FAIL, 11 s
INFO: PR / commits: PR 4 / 52ddcd11eb0c dc7c78445a2a (out/facts/verify-pr.txt)
SUMMARY: hermes-reviewer verify finished 2026-12-21T15:44:29+02:00: 16 PASS, 0 FAIL, 0 STOP, 20s total.
```

## 6. Network policies (`scripts/check-network.sh`)

```
## check-network.sh
INFO: targets: hermes 10.244.0.12, pr-bridge 10.244.0.11, a2a target hermes-r.hermes-review.svc.cluster.local:9900
PASS: allowed: hermes -> litellm.llm-gateway:4000
PASS: allowed: hermes -> pr-bridge.review:8080
PASS: blocked: hermes -> api.github.com:443 (resolved 140.82.121.6, connect timed out)
PASS: blocked: hermes -> kubernetes.default.svc:443
PASS: blocked: hermes -> pr-bridge.review:9999 (unlisted port)
PASS: blocked: pr-bridge.review -> hermes-r.hermes-review:9900
PASS: blocked: probe pod (default) -> hermes-r.hermes-review:9900
PASS: default-deny present in hermes-review, review, llm-gateway, kagent
SUMMARY: hermes-reviewer check-network finished 2026-12-21T19:33:18+02:00: 8 PASS, 0 FAIL, 0 STOP, 30s total.
```

## 7. Entry point (`scripts/check-entry.sh`)

```
## gateway / routes
NAME                                             CLASS    ADDRESS      PROGRAMMED   AGE
gateway.gateway.networking.k8s.io/hermes-entry   hermes   172.30.0.2   True         13m

NAME                                             HOSTNAMES   AGE
httproute.gateway.networking.k8s.io/kagent-a2a               13m
httproute.gateway.networking.k8s.io/kagent-ui                13m

## envoy-gateway-system pods/svc
NAME                                                     READY   STATUS    RESTARTS        AGE
pod/envoy-gateway-6b5c87bfcd-2tkmx                       1/1     Running   4 (110s ago)    13m
pod/envoy-kagent-hermes-entry-58e68d91-77dfdfcf5-kww4f   2/2     Running   4 (2m29s ago)   13m

NAME                                         TYPE        CLUSTER-IP     EXTERNAL-IP   PORT(S)                                            AGE
service/envoy-gateway                        ClusterIP   10.96.183.93   <none>        18000/TCP,18001/TCP,18002/TCP,19001/TCP,9443/TCP   13m
service/envoy-kagent-hermes-entry-58e68d91   NodePort    10.96.66.233   <none>        80:30080/TCP                                       13m

## check-entry.sh
INFO: entry answered after extra wait: 0s
INFO: Gateway kagent/hermes-entry Programmed: True
INFO: Services in envoy-gateway-system: envoy-gateway 18000: 18001: 18002: 19001: 9443:;envoy-kagent-hermes-entry-58e68d91 80:30080;
PASS: http://127.0.0.1:18080/ serves the kagent UI
PASS: A2A agent card via http://127.0.0.1:18080/api/a2a/kagent/hermes-review/.well-known/agent-card.json
PASS: entry not reachable on the LAN address 10.178.80.58:18080
PASS: no route reaches pr-bridge, LiteLLM or Hermes
PASS: no pod in ImagePullBackOff/ErrImageNeverPull
INFO: Pulling events in envoy-gateway-system: none
SUMMARY: hermes-reviewer check-entry finished 2026-12-21T19:32:48+02:00: 5 PASS, 0 FAIL, 0 STOP, 0s total.
```

## 8. Restart Hermes (`scripts/restart-hermes.sh`)

```
--- cluster
PASS: hr_up: cluster reachable (API, CoreDNS, DNS from a pod)

--- before
INFO: before: sandbox uid f22cba87-0b86-4f79-bb79-0199f4177970, pod uid be79252d-4407-4a63-b154-ebec83a0c04b, PVC data-hermes-r uid 3f304bc6-9597-4fda-b946-fd005e092a9c, runs 2

--- delete Sandbox hermes-review/hermes-r
PASS: Sandbox hermes-review/hermes-r deleted
INFO: old pod gone: after 6s

--- Flux recreates it
PASS: Flux asked to reconcile app-hermes
INFO: Sandbox and container hermes Ready: after 0s

--- after
INFO: after: sandbox uid 87c06d12-5c61-4099-a95c-123e00911cc8, pod uid a5df187e-d0f4-49b5-9542-7bea2934f683, PVC data-hermes-r uid 3f304bc6-9597-4fda-b946-fd005e092a9c
PASS: Sandbox recreated, same PVC UID 3f304bc6-9597-4fda-b946-fd005e092a9c
PASS: list_runs still lists 2 runs (before: 2)
SUMMARY: hermes-reviewer restart-hermes finished 2026-12-21T20:49:24+02:00: 5 PASS, 0 FAIL, 0 STOP, 97s total.
```
