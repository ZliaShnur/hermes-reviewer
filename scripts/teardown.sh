#!/usr/bin/env bash
# teardown.sh [--dry-run] - removes what scripts/bootstrap.sh created on this machine:
#   the kind cluster hermes, the local registry container kind-registry, the systemd model relay hermes-ollama-relay.
# Keeps: the download cache (HR_CACHE), the age key (/var/lib/hermes-reviewer/age.agekey) and everything on GitHub.
# --dry-run: prints each action as "WOULD: <command>" and executes nothing. Every command has a hard timeout.
set -u
DRY=0
case "${1:-}" in
  --dry-run) DRY=1 ;;
  "") ;;
  *) echo "usage: $0 [--dry-run]" >&2; exit 2 ;;
esac
HR_CACHE="${HR_CACHE:-$HOME/.cache/hermes-reviewer}"
UNIT=hermes-ollama-relay.service
RC=0

relay_down() {
  timeout 60 systemctl disable --now "$UNIT" || true
  timeout 15 rm -f "/etc/systemd/system/$UNIT"
  timeout 60 systemctl daemon-reload
}
act() { # act "DESCRIPTION" CMD...
  local d="$1"; shift
  if (( DRY )); then echo "WOULD: $d"; return 0; fi
  echo "RUN: $d"
  "$@" || { echo "FAILED: $d"; RC=1; }
}

act "timeout 300 kind delete cluster --name hermes" timeout 300 kind delete cluster --name hermes
act "timeout 60 docker rm -f kind-registry" timeout 60 docker rm -f kind-registry
act "systemctl disable --now hermes-ollama-relay; rm -f /etc/systemd/system/$UNIT; systemctl daemon-reload" relay_down

echo "KEEP: download cache $HR_CACHE (delete by hand: rm -rf \"$HR_CACHE\")"
echo "KEEP: age key /var/lib/hermes-reviewer/age.agekey (delete by hand: sudo rm -f /var/lib/hermes-reviewer/age.agekey)"
echo "KEEP: GitHub repo, branches and pull requests (not touched)"
(( DRY )) && echo "dry run: nothing was executed"
exit $RC
