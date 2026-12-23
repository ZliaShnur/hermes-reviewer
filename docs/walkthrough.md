<!-- DRIVER: fill each section with UNEDITED excerpts from the G10-final run on the cleaned head (and the G1 run-3
     bootstrap from a fresh clone). Keep real timestamps in pasted output. No narrative about how the project was
     built, no step ids, no out/ links (out/ is not in Git). Delete this comment and every TODO line. -->
# Walkthrough

Unedited output from one run on a fresh clone: bootstrap from Git, a pull request reviewed, the agent pod deleted in
the middle of a review, and the checks. Commands are the ones in the [README](../README.md).

## 1. Bootstrap from Git

```
$ bash scripts/bootstrap.sh --repo you/hermes-reviewer --pat-file /path/to/pr-bridge-token.txt
TODO: phase lines + SUMMARY from the fresh-clone bootstrap
```

```
$ flux get kustomizations
TODO: every Kustomization Ready at the same revision
```

## 2. A pull request is reviewed

```
$ bash scripts/open-sample-pr.sh --repo you/hermes-reviewer --pat-file /path/to/sample-pr-token.txt
TODO: PR_NUMBER= HEAD_SHA= BRANCH= PR_URL=
```

TODO: the journal steps (collected -> reviewed -> published) and the review on GitHub: one COMMENT, a few findings with
file, line, severity and suggested change. Link the PR.

## 3. Pod deleted mid-review

```
$ HR_PAT_FILE=/path/to/sample-pr-token.txt bash scripts/verify.sh
TODO: stage [5] lines: journal status at delete, pod uid / PVC uid before and after, exactly ONE review per commit
TODO: stage [6] lines: list_runs through kagent lists both commits
```

## 4. Durability: rollout from Git and reschedule

```
$ HR_PAT_FILE=/path/to/sample-pr-token.txt bash scripts/verify.sh --stage 8
TODO: D1 / D2 / D3 lines with run history, conversation history and memory store after each, SUMMARY
```

## 5. Opt-out with `no-check`

```
TODO: verify --stage 7: no review while labelled, one review after the label is removed
```

## 6. Network rules and entry point

```
$ bash scripts/check-network.sh
TODO: allowed and blocked lines, SUMMARY
$ bash scripts/check-entry.sh
TODO: lines, SUMMARY
```
