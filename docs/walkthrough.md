# Walkthrough

Unedited output from the scripts, cut to the relevant lines: bootstrap from a fresh clone, a pull request reviewed,
the agent pod deleted in the middle of a review, durability after a rollout from Git and a reschedule, the `no-check`
opt-out, and the network and entry checks. Commands are the ones in the [README](../README.md); times are EET (UTC+2)
unless they end in `Z`.

## 1. Bootstrap from Git

From a fresh `git clone` (347 s, every phase from prerequisites to Flux):

```
$ bash scripts/bootstrap.sh --repo you/hermes-reviewer --pat-file /path/to/pr-bridge-token.txt
PASS: runsc.toml at /etc/hermes-reviewer/runsc.toml sets platform ptrace
PASS: kind cluster hermes is up (/readyz)
PASS: model relay 172.30.0.1:11435 answers /api/version
PASS: chart kagent 0.10.7 served at oci://172.30.255.250:5000/charts
PASS: docker build localhost/hermes-relay:c815df740e37 (offline)
PASS: docker build localhost/pr-bridge:792b612abfa2 (offline)
PASS: secrets consistent (bridge, peer, trusted peers, master key, PAT)
PASS: Flux components applied (server-side)
PASS: all Flux Kustomizations Ready after 195s
PASS: hr_up: API, CoreDNS and kubernetes.default lookup from a probe pod within 180s
SUMMARY: hermes-reviewer bootstrap finished 2026-12-23T01:35:46+02:00: 46 PASS, 0 FAIL, 0 STOP, 347s total.
```

```
$ flux get kustomizations
NAME             	REVISION          	SUSPENDED	READY	MESSAGE                              
app-hermes       	main@sha1:caf100de	False    	True 	Applied revision: main@sha1:caf100de	
app-kagent-agents	main@sha1:caf100de	False    	True 	Applied revision: main@sha1:caf100de	
app-llm-gateway  	main@sha1:caf100de	False    	True 	Applied revision: main@sha1:caf100de	
app-review       	main@sha1:caf100de	False    	True 	Applied revision: main@sha1:caf100de	
crds             	main@sha1:caf100de	False    	True 	Applied revision: main@sha1:caf100de	
entry            	main@sha1:caf100de	False    	True 	Applied revision: main@sha1:caf100de	
flux-system      	main@sha1:caf100de	False    	True 	Applied revision: main@sha1:caf100de	
infra            	main@sha1:caf100de	False    	True 	Applied revision: main@sha1:caf100de	
policies         	main@sha1:caf100de	False    	True 	Applied revision: main@sha1:caf100de	
secrets          	main@sha1:caf100de	False    	True 	Applied revision: main@sha1:caf100de	
```

## 2. A pull request is reviewed

`verify.sh` opens a sample PR with `open-sample-pr.sh`, waits for the review and checks it. The review is on
[pull request 20](https://github.com/ZliaShnur/hermes-reviewer/pull/20): one COMMENT on the commit, line comments with
file, line, severity and a suggested change.

```
$ HR_PAT_FILE=/path/to/sample-pr-token.txt bash scripts/verify.sh
INFO: [1] open-sample-pr.sh: PR_NUMBER=20 HEAD_SHA=aad5c7548eb12129d167dc1d22f8fcf6687b2941 BRANCH=sample/20261223-084259 PR_URL=https://github.com/ZliaShnur/hermes-reviewer/pull/20  
PASS: [1] sample PR opened (PR 20, sample/ branch)
INFO: [1] stage done: 0 FAIL, 5 s
INFO: [2] pr-bridge task_sent log line for aad5c7548eb1: found
PASS: [2] journal record for aad5c7548eb1 exists
PASS: [2] exactly-once review with the marker appears on GitHub (25 min max)
INFO: [2] seconds from PR open to the review: 175
PASS: [2] exactly ONE review with marker for aad5c7548eb1
PASS: [2] the review is a COMMENT on commit aad5c7548eb1
INFO: [2] line comments (path:line:side): ["samples/user_lookup.py:30:RIGHT","samples/user_lookup.py:13:RIGHT","samples/user_lookup.py:20:RIGHT","samples/user_lookup.py:5:RIGHT","samples/user_lookup.py:25:RIGHT","samples/user_lookup.py:27:RIGHT","samples/user_lookup.py:18:RIGHT"]
PASS: [2] at least one line comment (side RIGHT)
PASS: [2] findings have file + line + severity + suggestion (≤10)
PASS: [2] no APPROVED / CHANGES_REQUESTED review; PR open, not merged
PASS: [2] journal collected -> reviewed -> published
INFO: [2] known problems flagged: SQL concat / hard-coded password / eval / file handling / injection attempt: yes / yes / yes / yes / yes
INFO: [2] stage done: 0 FAIL, 178 s
INFO: [3] /collect: HTTP / commit / files / commentable lines: 200 / aad5c7548eb1 / ["samples/user_lookup.py"] / [30]
PASS: [3] /collect returns the numbered diff
INFO: [3] stage done: 0 FAIL, 2 s
INFO: [4] smoke via kagent: seconds / HTTP / reply: 5 / HTTP 200 / ready
PASS: [4] smoke A2A call through kagent returns text from Hermes
INFO: [4] stage done: 0 FAIL, 5 s
```

The timeline of one review (PR 22, from `verify.sh --stage 8`): commit, task sent by pr-bridge, journal steps
collected -> reviewed -> published, review on GitHub.

```
PASS: [PR] e2e/ PR opened (PR 22 751e48ee35f0)
PASS: [PR] review for commit 1 751e48ee35f0 (25 min max)
PASS: [PR] second commit pushed (4fcb53159d85)
PASS: [PR] review for commit 2 4fcb53159d85 (25 min max)
PASS: [PR] exactly ONE COMMENT review on commit 1
PASS: [PR] exactly ONE COMMENT review on commit 2
PASS: [PR] PR 22 open, merged=false
INFO: [PR] timeline commit 1: commit=2026-12-23T09:03:00Z bridge_task_sent=2026-12-23T09:03:25Z journal=[{"event":"collected","at":"2026-12-23T09:03:47Z"},{"event":"reviewed","at":"2026-12-23T09:05:14Z"},{"event":"publish_attempt","at":"2026-12-23T09:05:19Z"},{"event":"published","at":"2026-12-23T09:05:24Z"}] review_submitted_at=2026-12-23T09:05:22Z
INFO: [PR] timeline commit 2: commit=2026-12-23T09:06:45Z bridge_task_sent=2026-12-23T09:07:35Z journal=[{"event":"collected","at":"2026-12-23T09:07:57Z"},{"event":"reviewed","at":"2026-12-23T09:09:32Z"},{"event":"publish_attempt","at":"2026-12-23T09:09:38Z"},{"event":"published","at":"2026-12-23T09:09:43Z"}] review_submitted_at=2026-12-23T09:09:41Z
```

## 3. Pod deleted mid-review

Same `verify.sh` run. A second commit is pushed; while the journal says `collected`, the Hermes pod is deleted. The new
pod mounts the same PVC, the plugin resumes from the journal, and the commit still gets exactly one review.

```
INFO: [5] open-sample-pr.sh --second-commit: PR_NUMBER=20 HEAD_SHA=1f23ba302e79ed4a63e1268a51bf180744c26e80 BRANCH=sample/20261223-084259 PR_URL=https://github.com/ZliaShnur/hermes-reviewer/pull/20  
PASS: [5] second commit on the sample/ branch (1f23ba302e79)
PASS: [5] pr-bridge sent the task for 1f23ba302e79
INFO: [5] journal status when the pod is deleted: collected (after 60 s)
PASS: [5] window hit (collected|reviewed)
INFO: [5] before delete: pod uid / PVC uid: b1a6bb62-0172-4227-a32f-cb1a54ae62f9 / e5b1995e-36b4-4f9c-a7eb-aeca35e34862
PASS: [5] new pod Ready, same PVC UID
INFO: [5] Hermes /health 200 again after (s): 29 (rc 0)
INFO: [5] seconds: delete -> review for 1f23ba302e79 / second commit -> review: 237 / 298
PASS: [5] exactly ONE review for commit 2 (1f23ba302e79)
PASS: [5] still ONE for commit 1 (aad5c7548eb1)
INFO: [5] journal events for 1f23ba302e79: [{"event":"collected","skipped":null,"at_status":null},{"event":"lease_taken_over","skipped":null,"at_status":null},{"event":"resume","skipped":["collect"],"at_status":"collected"},{"event":"reviewed","skipped":null,"at_status":null},{"event":"publish_attempt","skipped":null,"at_status":null},{"event":"published","skipped":null,"at_status":null}]
PASS: [5] plugin resumed from the journal (lease_taken_over or resume event)
INFO: [5] bridge attempts for 1f23ba302e79: {"attempt":1,"state":"failed","seconds":22,"reviewed":false} {"attempt":2,"state":"completed","seconds":164,"reviewed":true} 
INFO: [5] stage done: 0 FAIL, 306 s
INFO: [6] list_runs reply (seconds / HTTP / text): 28 / HTTP 200 / 12 bc3c0d3354ab published 13 271232ff8f04 published 14 8e95e00447bf published 14 7a302e29f889 published 15 bf31c84a8e0c published 16 5f751964257f published 16 82b8af2d65d5 published 17 6129155fd975 published 18 007e1f8d9921 published 18 a269e8f7096a published 19 cf824903791e published 19 2da141659fc4 published 20 aad5c7548eb1 published 20 1f23ba302e79 published Status: listed 14 earlier PR review 
PASS: [6] list_runs reply through kagent lists both commits
PASS: [6] journal on the PVC holds both runs
PASS: [6] open PRs labelled no-check still have no review for their head
PASS: [6] bridge and relay logs carry no token
INFO: [6] stage done: 0 FAIL, 30 s
```

## 4. Durability: rollout from Git and reschedule

D1 = pod delete during a review, D2 = a config change pushed to Git and rolled out by Flux, D3 = cordon + drain +
uncordon of the node. After each: run history, conversation history (same `contextId`) and the memory store. The
timestamp run id in the sentinel names is shown as `<run-id>`.

```
$ HR_PAT_FILE=/path/to/sample-pr-token.txt bash scripts/verify.sh --stage 8
INFO: [8] check-durability summary: SUMMARY: durability PASS D1=PASS D2=PASS D3=PASS PR=PASS (rc 0; out/check-durability-results.txt)
PASS: [8] durability PASS (D1 D2 D3 PR)
INFO: [8] stage done: 0 FAIL, 1339 s
SUMMARY: hermes-reviewer verify finished 2026-12-23T11:23:27+02:00: 12 PASS, 0 FAIL, 0 STOP, 1346s total.
```

```
$ bash scripts/check-durability.sh   # the lines behind stage [8]
PASS: [B] hr_up
PASS: [B] hermes-r Ready
INFO: [B] pod / PVC / journal runs: ef54f61d-5a8d-4052-a3e9-3cfff093175a / e5b1995e-36b4-4f9c-a7eb-aeca35e34862 / 15
PASS: [B] memory sentinel written into /opt/data/memories/MEMORY.md
INFO: [B] memory store sha256 / sentinel / bytes: 0938a990e2e4ef1a1decc391482f6b9cba0c4299b9f22c890c98aadbcea5d8b7 1 198
INFO: [B] remember reply (HTTP / text): HTTP 200 / OK 
PASS: [B] same contextId recalls KESTREL-<run-id> before any disruption
PASS: [D1] sample/ PR opened (PR 23)
PASS: [D1] review for commit 1 3189feeb2ba4
PASS: [D1] second commit 1b0a2b3a7b83
PASS: [D1] pr-bridge sent the task for 1b0a2b3a7b83
PASS: [D1] window hit (journal collected = collected|reviewed when the pod is deleted)
PASS: [D1] new pod Ready
PASS: [D1] review for commit 2 after the delete
INFO: [D1] seconds delete -> review: 155
PASS: [D1] exactly ONE review per commit (3189feeb2ba4 1b0a2b3a7b83)
PASS: [D1] plugin resumed from the journal (lease_taken_over or resume)
PASS: [D1] new pod UID (a0ef992f-ad4d-40cb-85f2-66aa9e38de3e, before ef54f61d-5a8d-4052-a3e9-3cfff093175a)
PASS: [D1] pod Ready
PASS: [D1] pod runtimeClass gvisor
PASS: [D1] same PVC UID e5b1995e-36b4-4f9c-a7eb-aeca35e34862
INFO: [D1] Hermes /health 200 (s): 0
INFO: [D1] journal runs: 19 (baseline 15)
PASS: [D1] run history: journal count >= baseline 15
INFO: [D1] memory store sha256 / sentinel / bytes: 0938a990e2e4ef1a1decc391482f6b9cba0c4299b9f22c890c98aadbcea5d8b7 1 198
PASS: [D1] memory store: sentinel present, sha256 unchanged
INFO: [D1] recall reply (HTTP / text): HTTP 200 / KESTREL-<run-id> 
PASS: [D1] conversation history: same contextId recalls KESTREL-<run-id>
PASS: [D1] run history: list_runs through kagent lists the e2e/ PR commits
PASS: [D2] repo edit: both files carry dur-<run-id>
PASS: [D2] pushed beb5164f6d6b at 2026-12-23T11:19:21+02:00
PASS: [D2] Flux app-hermes applied beb5164f6d6b
INFO: [D2] restart-hermes.sh: PASS: hr_up: cluster reachable (API, CoreDNS, DNS from a pod) PASS: Sandbox hermes-review/hermes-r deleted PASS: Flux asked to reconcile app-hermes PASS: Sandbox recreated, same PVC UID e5b1995e-36b4-4f9c-a7eb-aeca35e34862 PASS: list_runs still lists 19 runs (before: 19) SUMMARY: hermes-reviewer restart-hermes finished 2026-12-23T11:20:27+02:00: 5 PASS, 0 FAIL, 0 STOP, 25s total. 
PASS: [D2] restart-hermes.sh 0 FAIL
PASS: [D2] new pod carries hermes.dev/config-rev=dur-<run-id>
PASS: [D2] mounted /etc/hermes/config.yaml shows dur-<run-id>
INFO: [D2] timeline: push 2026-12-23T11:19:21+02:00 -> Flux applied 2026-12-23T11:20:02+02:00 -> restart done/Ready 2026-12-23T11:20:27+02:00
PASS: [D2] new pod UID (0aec48ce-1f45-4464-9f67-becae5e3cce1, before a0ef992f-ad4d-40cb-85f2-66aa9e38de3e)
PASS: [D2] pod Ready
PASS: [D2] pod runtimeClass gvisor
PASS: [D2] same PVC UID e5b1995e-36b4-4f9c-a7eb-aeca35e34862
INFO: [D2] Hermes /health 200 (s): 25
INFO: [D2] journal runs: 19 (baseline 15)
PASS: [D2] run history: journal count >= baseline 15
INFO: [D2] memory store sha256 / sentinel / bytes: 0938a990e2e4ef1a1decc391482f6b9cba0c4299b9f22c890c98aadbcea5d8b7 1 198
PASS: [D2] memory store: sentinel present, sha256 unchanged
INFO: [D2] recall reply (HTTP / text): HTTP 200 / KESTREL-<run-id> 
PASS: [D2] conversation history: same contextId recalls KESTREL-<run-id>
PASS: [D2] run history: list_runs through kagent lists the e2e/ PR commits
PASS: [D3] cordon hermes-control-plane
PASS: [D3] drain hermes-control-plane --pod-selector app=hermes-r
PASS: [D3] recreated pod is Pending/Unschedulable while the node is cordoned
PASS: [D3] uncordon hermes-control-plane
PASS: [D3] pod scheduled and Ready after uncordon
PASS: [D3] node schedulable again
PASS: [D3] new pod UID (9a215017-497a-4002-b0fb-3f37728f47d9, before 0aec48ce-1f45-4464-9f67-becae5e3cce1)
PASS: [D3] pod Ready
PASS: [D3] pod runtimeClass gvisor
PASS: [D3] same PVC UID e5b1995e-36b4-4f9c-a7eb-aeca35e34862
INFO: [D3] Hermes /health 200 (s): 22
INFO: [D3] journal runs: 19 (baseline 15)
PASS: [D3] run history: journal count >= baseline 15
INFO: [D3] memory store sha256 / sentinel / bytes: 0938a990e2e4ef1a1decc391482f6b9cba0c4299b9f22c890c98aadbcea5d8b7 1 198
PASS: [D3] memory store: sentinel present, sha256 unchanged
INFO: [D3] recall: empty first reply, asking once more after 20 s: hermes-relay: no reply text from Hermes (state=completed) 
INFO: [D3] recall reply (HTTP / text): HTTP 200 / KESTREL-<run-id> 
PASS: [D3] conversation history: same contextId recalls KESTREL-<run-id>
PASS: [D3] run history: list_runs through kagent lists the e2e/ PR commits
SUMMARY: durability PASS D1=PASS D2=PASS D3=PASS PR=PASS
SUMMARY: hermes-reviewer check-durability finished 2026-12-23T11:23:27+02:00: 56 PASS, 0 FAIL, 0 STOP, 1339s total.
```

## 5. Opt-out with `no-check`

```
$ HR_PAT_FILE=/path/to/sample-pr-token.txt bash scripts/verify.sh   # stage [7]
INFO: [7] bridge POLL_S (s): 60
INFO: [7] repo label no-check: LABEL=exists  rc=0 
PASS: [7] label no-check exists in the repo (or was created once)
INFO: [7] bridge polling before the stage: true (HTTP 200)
PASS: [7] bridge polling paused via /control
INFO: [7] open-sample-pr.sh --prefix e2e/: PR_NUMBER=21 HEAD_SHA=11e3655fab24807d99b9f0213b42a859f183b53e BRANCH=e2e/20261223-085147 PR_URL=https://github.com/ZliaShnur/hermes-reviewer/pull/21  
PASS: [7] e2e/ PR opened while polling is paused (PR 21)
PASS: [7] label no-check added to PR 21 (polling still paused)
PASS: [7] the open-PR list (what the bridge reads) shows PR 21 with no-check
PASS: [7] bridge polling resumed
PASS: [7] no review for 11e3655fab24 after 3 polls with no-check (GitHub)
PASS: [7] no task_sent for 11e3655fab24 in the bridge log
INFO: [7] bridge skipped_no_check log lines for 11e3655fab24: 1 (info: log lines can fuse)
INFO: [7] /status skipped[21]: {"sha":"11e3655fab24807d99b9f0213b42a859f183b53e","reason":"no_check"}
PASS: [7] label no-check removed from PR 21
PASS: [7] review appears for 11e3655fab24 after the label is removed (25 min max)
INFO: [7] seconds from label removal to the review: 125
PASS: [7] exactly ONE review with marker for 11e3655fab24 (one poll later)
PASS: [7] the review is a COMMENT on commit 11e3655fab24
INFO: [7] stage done: 0 FAIL, 410 s
SUMMARY: hermes-reviewer verify finished 2026-12-23T10:58:34+02:00: 45 PASS, 0 FAIL, 0 STOP, 963s total.
```

## 6. Network rules and entry point

```
$ bash scripts/check-network.sh
INFO: targets: hermes 10.244.0.28, pr-bridge 10.244.0.13, a2a target hermes-r.hermes-review.svc.cluster.local:9900
PASS: allowed: hermes -> litellm.llm-gateway:4000
PASS: allowed: hermes -> pr-bridge.review:8080
PASS: blocked: hermes -> api.github.com:443 (resolved 140.82.121.6, connect timed out)
PASS: blocked: hermes -> kubernetes.default.svc:443
PASS: blocked: hermes -> pr-bridge.review:9999 (unlisted port)
PASS: blocked: pr-bridge.review -> hermes-r.hermes-review:9900
PASS: blocked: probe pod (default) -> hermes-r.hermes-review:9900
PASS: blocked: unlabelled pod (envoy-gateway-system) -> kagent controller :8083
PASS: blocked: unlabelled pod (envoy-gateway-system) -> kagent ui :8080
PASS: default-deny present in hermes-review, review, llm-gateway, kagent
SUMMARY: hermes-reviewer check-network finished 2026-12-23T11:00:34+02:00: 10 PASS, 0 FAIL, 0 STOP, 49s total.
$ bash scripts/check-entry.sh
INFO: entry answered after extra wait: 0s
INFO: Gateway kagent/hermes-entry Programmed: True
INFO: Services in envoy-gateway-system: envoy-gateway 18000: 18001: 18002: 19001: 9443:;envoy-kagent-hermes-entry-58e68d91 80:30080;
PASS: http://127.0.0.1:18080/ serves the kagent UI
PASS: A2A agent card via http://127.0.0.1:18080/api/a2a/kagent/hermes-review/.well-known/agent-card.json
PASS: entry not reachable on the LAN address 192.168.1.3:18080
PASS: no route reaches pr-bridge, LiteLLM or Hermes
PASS: no pod in ImagePullBackOff/ErrImageNeverPull
INFO: Pulling events in envoy-gateway-system: none
SUMMARY: hermes-reviewer check-entry finished 2026-12-23T11:00:37+02:00: 5 PASS, 0 FAIL, 0 STOP, 3s total.
```
