#!/usr/bin/env bash
# check-entry.sh - the single entry point (plan Task 10, design rule 8). Results: out/check-entry-results.txt (fresh per run).
# Entry = 127.0.0.1:18080 (kind extraPortMapping, listenAddress 127.0.0.1) -> node port 30080 -> Envoy Gateway `kagent/hermes-entry`.
# Routes: `/api/a2a/` -> kagent-controller:8083, `/` -> kagent-ui:8080. Nothing may route to Hermes, pr-bridge or LiteLLM.
# The LAN check is the port of the S01 "Entry point is NOT reachable on the LAN address" check (WSL mirrored networking:
# eth0 carries the Windows LAN address). No token is read here; no Secret is read or printed.
#   bash scripts/check-entry.sh [--no-hr-up]
set -u
export PYTHONDONTWRITEBYTECODE=1 GIT_TERMINAL_PROMPT=0
HR_NAME=check-entry; source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
cd "$HR_ROOT" || exit 2

ENTRY_PORT="${ENTRY_PORT:-18080}"
ENTRY="http://127.0.0.1:$ENTRY_PORT"
EG_NS=envoy-gateway-system
# kagent 0.10 serves the A2A 0.3 card name (spike 04b); the old agent.json path answers with a JSON-RPC error.
AGENT_CARD="/api/a2a/kagent/hermes-review/.well-known/agent-card.json"
# Paths that would only answer if a route reached pr-bridge (/collect), LiteLLM (/v1/models) or Hermes A2A :9900 (agent card at /).
NO_ROUTE_PATHS=(/collect /v1/models /.well-known/agent.json)

_kc() { timeout 20 kubectl --context "$HR_CONTEXT" "$@"; }
# fetch URL -> sets CODE (http code, 000 = no connection) and BODY (file); curl output to the details log
BODY="$OUT_DIR/check-entry-body.tmp"
fetch() {
  CODE="$(timeout 20 curl -sS -m 10 -o "$BODY" -w '%{http_code}' "$1" 2>>"$DETAILS")"; CODE="${CODE:-000}"
  echo "> GET $1 -> $CODE ($(head -c 200 "$BODY" 2>/dev/null | tr -d '\n\r'))" >>"$DETAILS"
}

step "cluster"
if [[ "${1:-}" != --no-hr-up ]]; then hr_up || stop "hr_up failed (see out/check-entry-details.log)"; fi
# Cold start: right after hr_up the Envoy data-plane pod / node port may not serve yet (http 000). Bounded wait, then check.
timeout 200 kubectl --context "$HR_CONTEXT" -n "$EG_NS" wait --for=condition=Ready pod \
  -l gateway.envoyproxy.io/owning-gateway-name=hermes-entry --timeout=180s >>"$DETAILS" 2>&1
waited=0
until [[ "$(timeout 10 curl -s -m 5 -o /dev/null -w '%{http_code}' "$ENTRY/" 2>/dev/null)" =~ ^[1-5][0-9][0-9]$ ]] || (( waited >= 120 )); do
  sleep 5; waited=$((waited + 5))
done
info "entry answered after extra wait" "${waited}s"
gw="$(_kc -n kagent get gateway hermes-entry -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>>"$DETAILS")"
info "Gateway kagent/hermes-entry Programmed" "${gw:-absent}"
svc="$(_kc -n "$EG_NS" get svc -o jsonpath='{range .items[*]}{.metadata.name}{range .spec.ports[*]} {.port}:{.nodePort}{end}{";"}{end}' 2>>"$DETAILS")"
info "Services in $EG_NS" "${svc:-none}"

step "entry serves kagent"
fetch "$ENTRY/"
if [[ $CODE == 200 ]] && grep -qi kagent "$BODY"; then _rec PASS "$ENTRY/ serves the kagent UI"
else _rec FAIL "$ENTRY/ serves the kagent UI (http $CODE)"; fi
fetch "$ENTRY$AGENT_CARD"
if [[ $CODE == 200 ]] && jq -e '.name and .url' "$BODY" >>"$DETAILS" 2>&1; then
  _rec PASS "A2A agent card via $ENTRY$AGENT_CARD"
else _rec FAIL "A2A agent card via $ENTRY$AGENT_CARD (http $CODE)"; fi

step "entry is local only"
LAN="$(ip -4 -o addr show dev eth0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)"
[[ -n $LAN ]] || LAN="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}' | head -1)"
if [[ -z $LAN ]]; then _rec FAIL "entry not reachable on the LAN address (no LAN address found)"
else
  fetch "http://$LAN:$ENTRY_PORT/"
  if [[ $CODE == 000 ]]; then _rec PASS "entry not reachable on the LAN address $LAN:$ENTRY_PORT"
  else _rec FAIL "entry not reachable on the LAN address $LAN:$ENTRY_PORT (http $CODE)"; fi
fi

step "no route to the app"
bad=()
for p in "${NO_ROUTE_PATHS[@]}"; do fetch "$ENTRY$p"; [[ $CODE == 404 ]] || bad+=("$p=$CODE"); done
if (( ${#bad[@]} == 0 )); then _rec PASS "no route reaches pr-bridge, LiteLLM or Hermes"
else _rec FAIL "no route reaches pr-bridge, LiteLLM or Hermes (want 404: ${bad[*]})"; fi
rm -f "$BODY"

step "image pulls"
no_pull_errors() {
  local bad
  bad="$(_kc get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{range .status.initContainerStatuses[*]} {.state.waiting.reason}{end}{range .status.containerStatuses[*]} {.state.waiting.reason}{end}{"\n"}{end}' \
         | grep -E 'ImagePullBackOff|ErrImagePull|ErrImageNeverPull')"
  echo "${bad:-none}"; [[ -z $bad ]]
}
check "no pod in ImagePullBackOff/ErrImageNeverPull" no_pull_errors
pulls="$(_kc -n "$EG_NS" get events --field-selector reason=Pulling -o jsonpath='{range .items[*]}{.involvedObject.name}: {.message}{"\n"}{end}' 2>/dev/null | sort -u)"
echo "$pulls" >>"$DETAILS"
info "Pulling events in $EG_NS" "$( [[ -z $pulls ]] && echo none || echo "$(grep -c . <<<"$pulls"): $(tr '\n' ';' <<<"$pulls")")"

summary
[[ $(_fails) == 0 ]]
