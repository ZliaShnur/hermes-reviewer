# SOPS/age secrets for hermes-reviewer (sourced by scripts/bootstrap.sh after common.sh and locks.sh).
#
# - Tools: flux, sops, age, age-keygen are installed from $HR_CACHE/tools (sha256 from bootstrap/tools.lock).
# - Age key: /var/lib/hermes-reviewer/age.agekey (dir 0700, file 0600, X25519). Never copied, printed or logged.
#   Only its PUBLIC recipient goes into .sops.yaml.
# - Secrets: exactly the five secrets/*.sops.yaml files below. Tokens are `openssl rand -hex 32`, held in shell
#   variables only. Secret YAML is built by `kubectl create secret --dry-run=client --from-env-file=/dev/stdin` and
#   piped straight into `sops encrypt`: no plaintext file is ever written. The encrypted output goes to a temp file in
#   secrets/ (.tmp-*, gitignored), is checked (sops: + mac: present, every data value ENC[...], decrypts again) and
#   only then moved into place. All five are checked before any is moved.
# - Reuse: if every existing secrets/*.sops.yaml decrypts with the key and the values are consistent, they are reused.
#   Missing files are generated from the existing values (sec_prepare). github-pat is re-encrypted only when its token
#   no longer matches --pat-file (sha256 compare). If any present file does not decrypt, or the values conflict, all
#   five are regenerated.
# - Consistency (sec_consistent): pr-bridge-token.token == hermes-review-tokens.PR_BRIDGE_TOKEN;
#   A2A_PEER_TOKENS == kagent-relay:<hermes-review-peer.token>; A2A_TRUSTED_PEERS == kagent-relay;
#   LITELLM_API_KEY == litellm-keys.LITELLM_MASTER_KEY; API_SERVER_KEY not empty.
# Never use `set -x` here. Never pass a value as a command argument (check() logs arguments): functions read globals.

HR_STATE_DIR="${HR_STATE_DIR:-/var/lib/hermes-reviewer}"
AGE_KEY="$HR_STATE_DIR/age.agekey"
SEC_DIR="$HR_ROOT/secrets"
SOPS_CONFIG="$HR_ROOT/.sops.yaml"
SEC_NAMES=(github-pat pr-bridge-token hermes-review-tokens hermes-review-peer litellm-keys)
declare -A SEC_NS=([github-pat]=review [pr-bridge-token]=review [hermes-review-tokens]=hermes-review
                   [hermes-review-peer]=kagent [litellm-keys]=llm-gateway)
declare -A SEC_TMP=()
SEC_WRITE=()          # names to (re)write this run
SEC_CHANGED=0         # 1 when a file in secrets/ or .sops.yaml changed
V_PAT="" V_BRIDGE="" V_PEER="" V_API="" V_MASTER=""

sec_file() { echo "$SEC_DIR/$1.sops.yaml"; }
secrets_cleanup() { local t; for t in "${SEC_TMP[@]}"; do rm -f "$t"; done; SEC_TMP=(); }

# ---------------------------------------------------------------- tools
_inst() { cmp -s "$1" "/usr/local/bin/$2" || install -m 0755 "$1" "/usr/local/bin/$2"; }
tools_install() { # flux, sops, age, age-keygen from the cache, sha256-checked; installed only when they differ
  local n v u s f d rc=0 seen=0
  d="$(mktemp -d)"
  while read -r n v u s _; do
    case "$n" in flux|sops|age) ;; *) continue ;; esac
    f="$(tool_file "$n" "$v" "$u")"
    sha_ok "$f" "$s" || { echo "tool $n $v: $f missing or sha256 mismatch"; rc=1; continue; }
    case "$n" in
      flux) timeout 120 tar -xzf "$f" -C "$d" flux && _inst "$d/flux" flux || rc=1 ;;
      sops) _inst "$f" sops || rc=1 ;;
      age)  timeout 120 tar -xzf "$f" -C "$d" age/age age/age-keygen \
              && _inst "$d/age/age" age && _inst "$d/age/age-keygen" age-keygen || rc=1 ;;
    esac
    seen=$((seen + 1)); echo "tool $n $v ok"
  done < <(lock_rows "$LOCK_DIR/tools.lock")
  rm -rf "$d"
  (( rc == 0 && seen == 3 )) && command -v openssl >/dev/null
}

# ---------------------------------------------------------------- age key + .sops.yaml
age_key_ensure() {
  install -d -m 0700 -o root -g root "$HR_STATE_DIR" || return 1
  chmod 0700 "$HR_STATE_DIR"
  if [[ ! -s $AGE_KEY ]]; then
    ( umask 077; timeout 30 age-keygen -o "$AGE_KEY" 2>/dev/null ) || { rm -f "$AGE_KEY"; return 1; }
    echo "age key created at $AGE_KEY"
  fi
  chmod 0600 "$AGE_KEY"
  AGE_RECIPIENT="$(timeout 30 age-keygen -y "$AGE_KEY" 2>/dev/null)"
  # X25519 recipient (age1...), not a post-quantum one (age1pq...)
  [[ $AGE_RECIPIENT == age1* && $AGE_RECIPIENT != age1pq* ]] || return 1
  echo "age recipient (public): $AGE_RECIPIENT"
}
sops_config_write() { # .sops.yaml with the public recipient; rewritten only when it changes (fork / new key)
  local t; t="$(mktemp)"
  cat >"$t" <<EOF
# SOPS rules for secrets/*.sops.yaml. Only data/stringData values are encrypted.
# The age recipient below is PUBLIC; the private key stays in /var/lib/hermes-reviewer/age.agekey (never in Git).
# scripts/bootstrap.sh writes this file (phase secrets).
creation_rules:
  - path_regex: (^|/)secrets/[^/]+\.sops\.yaml\$
    encrypted_regex: ^(data|stringData)\$
    age: $AGE_RECIPIENT
EOF
  if ! cmp -s "$t" "$SOPS_CONFIG"; then
    install -m 0644 "$t" "$SOPS_CONFIG"; SEC_CHANGED=1; echo ".sops.yaml written (recipient $AGE_RECIPIENT)"
  fi
  rm -f "$t"
}

# ---------------------------------------------------------------- sops helpers (values never printed)
_sops() { ( cd "$HR_ROOT" && SOPS_AGE_KEY_FILE="$AGE_KEY" timeout 60 sops --config "$SOPS_CONFIG" "$@" ); }
sec_get() { # FILE KEY -> decoded value on stdout (for capture into a variable only)
  local b
  b="$(_sops decrypt --input-type yaml --extract "[\"data\"][\"$2\"]" "$1" 2>/dev/null)" || return 1
  [[ -n $b ]] || return 1
  printf '%s' "$b" | base64 -d 2>/dev/null
}
sec_decrypts() { _sops decrypt --input-type yaml --output-type yaml "$1" >/dev/null 2>&1; }
sec_values_encrypted() { # every data value is ENC[AES256_GCM,...]
  awk '/^data:/{d=1;next} /^[^ ]/{d=0} d && /^[ ]+[^ ]/{n++; sub(/^[ ]+[^:]+:[ ]*/,""); if ($0 !~ /^ENC\[AES256_GCM,/) bad++}
       END{exit !(n>0 && bad==0)}' "$1"
}
_sha() { sha256sum | cut -d' ' -f1; }
gen_token() { local t; t="$(timeout 10 openssl rand -hex 32 2>/dev/null)"; [[ ${#t} == 64 ]] || return 1; printf '%s' "$t"; }

# ---------------------------------------------------------------- plan: reuse / generate
sec_prepare() { # sets V_* and SEC_WRITE; prints names and decisions only
  local n f bad=0 have=() b1="" b2="" p1="" p2="" m1="" m2="" tp="" pat_git=""
  V_PAT="$(tr -d '\r\n' <"$PAT_FILE" 2>/dev/null)"
  [[ -n $V_PAT ]] || { echo "PAT file empty or unreadable"; return 1; }
  declare -A ok=()
  for n in "${SEC_NAMES[@]}"; do
    f="$(sec_file "$n")"; [[ -f $f ]] || continue
    if sec_decrypts "$f"; then ok[$n]=1; have+=("$n"); else bad=1; echo "secrets/$n.sops.yaml does not decrypt with $AGE_KEY"; fi
  done
  if (( bad == 0 )); then
    [[ -n ${ok[pr-bridge-token]:-} ]] && b1="$(sec_get "$(sec_file pr-bridge-token)" token)"
    [[ -n ${ok[hermes-review-peer]:-} ]] && p1="$(sec_get "$(sec_file hermes-review-peer)" token)"
    [[ -n ${ok[litellm-keys]:-} ]] && m1="$(sec_get "$(sec_file litellm-keys)" LITELLM_MASTER_KEY)"
    [[ -n ${ok[github-pat]:-} ]] && pat_git="$(sec_get "$(sec_file github-pat)" token)"
    if [[ -n ${ok[hermes-review-tokens]:-} ]]; then
      f="$(sec_file hermes-review-tokens)"
      b2="$(sec_get "$f" PR_BRIDGE_TOKEN)"; m2="$(sec_get "$f" LITELLM_API_KEY)"; V_API="$(sec_get "$f" API_SERVER_KEY)"
      p2="$(sec_get "$f" A2A_PEER_TOKENS)"; tp="$(sec_get "$f" A2A_TRUSTED_PEERS)"
      if [[ $p2 != kagent-relay:?* || $tp != kagent-relay || -z $b2 || -z $m2 || -z $V_API ]]; then
        bad=1; echo "secrets/hermes-review-tokens.sops.yaml has missing or malformed keys"
      fi
      p2="${p2#kagent-relay:}"
    fi
    { [[ -n $b1 && -n $b2 && $b1 != "$b2" ]] || [[ -n $p1 && -n $p2 && $p1 != "$p2" ]] || [[ -n $m1 && -n $m2 && $m1 != "$m2" ]]; } \
      && { bad=1; echo "existing secrets are inconsistent with each other"; }
  fi
  SEC_WRITE=()
  if (( bad )); then
    echo "regenerating all five secrets"
    b1="" b2="" p1="" p2="" m1="" m2="" V_API="" pat_git=""
    SEC_WRITE=("${SEC_NAMES[@]}")
  else
    for n in "${SEC_NAMES[@]}"; do [[ -n ${ok[$n]:-} ]] || SEC_WRITE+=("$n"); done
    if [[ -n ${ok[github-pat]:-} && "$(printf '%s' "$pat_git" | _sha)" != "$(printf '%s' "$V_PAT" | _sha)" ]]; then
      echo "github-pat no longer matches --pat-file: re-encrypting it"; SEC_WRITE+=(github-pat)
    fi
    echo "reused: ${have[*]:-none}"
  fi
  V_BRIDGE="${b1:-$b2}"; V_PEER="${p1:-$p2}"; V_MASTER="${m1:-$m2}"
  [[ -n $V_BRIDGE ]] || V_BRIDGE="$(gen_token)" || return 1
  [[ -n $V_PEER ]]   || V_PEER="$(gen_token)"   || return 1
  [[ -n $V_MASTER ]] || V_MASTER="$(gen_token)" || return 1
  [[ -n $V_API ]]    || V_API="$(gen_token)"    || return 1
  echo "to write: ${SEC_WRITE[*]:-none}"
}

# ---------------------------------------------------------------- render + encrypt
sec_payload() { # NAME -> env-file lines on stdout (bash builtin printf only: values never reach argv)
  case "$1" in
    github-pat)           printf 'token=%s\n' "$V_PAT" ;;
    pr-bridge-token)      printf 'token=%s\n' "$V_BRIDGE" ;;
    hermes-review-tokens) printf 'A2A_PEER_TOKENS=kagent-relay:%s\nA2A_TRUSTED_PEERS=kagent-relay\nAPI_SERVER_KEY=%s\nLITELLM_API_KEY=%s\nPR_BRIDGE_TOKEN=%s\n' \
                            "$V_PEER" "$V_API" "$V_MASTER" "$V_BRIDGE" ;;
    hermes-review-peer)   printf 'token=%s\n' "$V_PEER" ;;
    litellm-keys)         printf 'LITELLM_MASTER_KEY=%s\n' "$V_MASTER" ;;
    *) return 1 ;;
  esac
}
sec_encrypt_tmp() { # NAME -> encrypted, verified temp file in SEC_TMP[NAME]
  local n="$1" t rc
  t="$(mktemp "$SEC_DIR/.tmp-$n.XXXXXX")" || return 1
  SEC_TMP[$n]="$t"
  sec_payload "$n" \
    | timeout 30 kubectl create secret generic "$n" -n "${SEC_NS[$n]}" --from-env-file=/dev/stdin --dry-run=client -o yaml 2>/dev/null \
    | _sops encrypt --filename-override "secrets/$n.sops.yaml" /dev/stdin >"$t" 2>/dev/null
  rc=("${PIPESTATUS[@]}")
  [[ ${rc[*]} == "0 0 0" ]] || { echo "encrypt $n: pipeline rc ${rc[*]}"; return 1; }
  grep -q '^sops:' "$t" && grep -qE '^[[:space:]]+mac:' "$t" || { echo "encrypt $n: no sops:/mac:"; return 1; }
  sec_values_encrypted "$t" || { echo "encrypt $n: a data value is not ENC[...]"; return 1; }
  sec_decrypts "$t" || { echo "encrypt $n: output does not decrypt"; return 1; }
  echo "encrypt $n: ok"
}

# ---------------------------------------------------------------- consistency + fingerprint
sec_consistent() { # decrypts the five files in secrets/ and checks the Shared-names rules; prints names only
  local d="$SEC_DIR" b1 b2 p1 p2 tp m1 m2 a pat n
  for n in "${SEC_NAMES[@]}"; do [[ -s $(sec_file "$n") ]] || { echo "missing $n"; return 1; }; done
  b1="$(sec_get "$d/pr-bridge-token.sops.yaml" token)"
  b2="$(sec_get "$d/hermes-review-tokens.sops.yaml" PR_BRIDGE_TOKEN)"
  p1="$(sec_get "$d/hermes-review-peer.sops.yaml" token)"
  p2="$(sec_get "$d/hermes-review-tokens.sops.yaml" A2A_PEER_TOKENS)"
  tp="$(sec_get "$d/hermes-review-tokens.sops.yaml" A2A_TRUSTED_PEERS)"
  m1="$(sec_get "$d/litellm-keys.sops.yaml" LITELLM_MASTER_KEY)"
  m2="$(sec_get "$d/hermes-review-tokens.sops.yaml" LITELLM_API_KEY)"
  a="$(sec_get "$d/hermes-review-tokens.sops.yaml" API_SERVER_KEY)"
  pat="$(sec_get "$d/github-pat.sops.yaml" token)"
  [[ -n $b1 && $b1 == "$b2" ]]              || { echo "PR_BRIDGE_TOKEN != pr-bridge-token.token"; return 1; }
  [[ -n $p1 && $p2 == "kagent-relay:$p1" ]] || { echo "A2A_PEER_TOKENS != kagent-relay:<hermes-review-peer.token>"; return 1; }
  [[ $tp == kagent-relay ]]                 || { echo "A2A_TRUSTED_PEERS != kagent-relay"; return 1; }
  [[ -n $m1 && $m1 == "$m2" ]]              || { echo "LITELLM_API_KEY != LITELLM_MASTER_KEY"; return 1; }
  [[ -n $a ]]                               || { echo "API_SERVER_KEY empty"; return 1; }
  [[ "$(printf '%s' "$pat" | _sha)" == "$(tr -d '\r\n' <"$PAT_FILE" | _sha)" ]] || { echo "github-pat.token != --pat-file"; return 1; }
  echo "consistent: bridge, peer, trusted peers, master key, API key, PAT (sha256)"
}
sec_fingerprint() { # salted sha256 over the generated tokens (not the PAT). Salt + log live in $HR_STATE_DIR (0600),
  # never in out/ or a log. Prints only "equal"/"differs" against the previous run, never the value.
  local fp prev salt="$HR_STATE_DIR/fp.salt" log="$HR_STATE_DIR/secrets-fingerprint.log"
  ( umask 077; [[ -s $salt ]] || timeout 10 openssl rand -hex 32 >"$salt" 2>/dev/null ) || return 1
  [[ -s $salt ]] || return 1
  chmod 0600 "$salt"
  fp="$( { cat "$salt"
           printf 'b=%s\n' "$(sec_get "$SEC_DIR/pr-bridge-token.sops.yaml" token)"
           printf 'p=%s\n' "$(sec_get "$SEC_DIR/hermes-review-peer.sops.yaml" token)"
           printf 'm=%s\n' "$(sec_get "$SEC_DIR/litellm-keys.sops.yaml" LITELLM_MASTER_KEY)"
           printf 'a=%s\n' "$(sec_get "$SEC_DIR/hermes-review-tokens.sops.yaml" API_SERVER_KEY)"; } | _sha)"
  [[ ${#fp} == 64 ]] || return 1
  prev="$(tail -1 "$log" 2>/dev/null | grep -o 'fp=[0-9a-f]*')"
  ( umask 077; echo "$(date -Is) fp=$fp" >>"$log" ) || return 1
  chmod 0600 "$log"
  if [[ -z $prev ]]; then echo "token fingerprint recorded (first run)"
  elif [[ $prev == "fp=$fp" ]]; then echo "token fingerprint recorded: equal"
  else echo "token fingerprint recorded: differs"; fi
}

# ---------------------------------------------------------------- phase body
secrets_run() { # called by phase_secrets; one PASS/FAIL line per stage
  check "tools: flux v2.10.2, sops v3.13.3, age v1.3.2 from the cache (sha256 ok), openssl present" tools_install \
    || stop "secrets: tools missing (run scripts/prefetch.sh)"
  check "age key $AGE_KEY present (dir 0700, file 0600, X25519)" age_key_ensure || stop "secrets: age key"
  check ".sops.yaml carries the public age recipient" sops_config_write || stop "secrets: .sops.yaml"
  check "secrets plan (reuse / generate)" sec_prepare || stop "secrets: could not prepare values"
  local n
  for n in "${SEC_WRITE[@]}"; do
    if ! check "encrypt secrets/$n.sops.yaml (temp file, sops: + mac: + ENC values + decrypts)" sec_encrypt_tmp "$n"; then
      echo "FAIL: encrypt $n"; secrets_cleanup; summary; exit 1
    fi
  done
  for n in "${SEC_WRITE[@]}"; do chmod 0644 "${SEC_TMP[$n]}"; mv -f "${SEC_TMP[$n]}" "$(sec_file "$n")" && unset "SEC_TMP[$n]"; SEC_CHANGED=1; done
  secrets_cleanup
  info "secrets" "written: ${SEC_WRITE[*]:-none (all reused)}"
  check "secrets consistent (bridge, peer, trusted peers, master key, PAT)" sec_consistent || stop "secrets: inconsistent"
  check "token fingerprint recorded (salted, $HR_STATE_DIR/secrets-fingerprint.log, 0600)" sec_fingerprint
  V_PAT="" V_BRIDGE="" V_PEER="" V_API="" V_MASTER=""
}
