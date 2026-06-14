#!/usr/bin/env bash
# openclaw-release-watch :: check
#
# Single entry point. By default it is read-only.
#
#   check.sh                       # print latest version, score, decision
#   check.sh --dry-run-update      # also run 'openclaw update --dry-run'
#   check.sh --apply               # apply update if decision == 'update' or 'warn'
#   check.sh --apply --yes         # non-interactive
#   check.sh --json                # raw JSON decision (for cron/agent)
#   check.sh --quiet               # print only the one-line decision
#
# Override thresholds (env):
#   OW_UPDATE_MIN_SCORE   default 8.2
#   OW_WARN_MIN_SCORE     default 6.8
#   OW_HOLD_MIN_SCORE     default 5.2
#   OW_BLOCK_BELOW        default 3.5
#   OW_APPLY_ON_WARN      default 0    (1 = --apply will also apply on 'warn')
#   OW_SKIP_PRERELEASE    default 1    (skip beta/rc/dev tags)
#
# State files are written to $REPO_ROOT/local/state/. The script resolves
# $REPO_ROOT the same way the SKILL.md does: walk the known install locations
# until one yields a directory that has both `local/` and `skills/` siblings.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- Resolve $REPO_ROOT (matches SKILL.md resolution) ------------------------
REPO_ROOT=""
for d in \
  "$HOME/.claude/skills/openclaw-release-watch" \
  "$HOME/.openclaw/skills/openclaw-release-watch" \
  "$HOME/.codex/skills/openclaw-release-watch" \
  "$SCRIPT_DIR/.."; do
  if [ -e "$d" ]; then
    resolved="$(readlink "$d" 2>/dev/null || echo "$d")"
    # $resolved is a single skill directory, so two levels up is the repo root
    candidate="$(cd "$resolved/../.." 2>/dev/null && pwd)"
    if [ -d "$candidate/local" ] && [ -d "$candidate/skills" ]; then
      REPO_ROOT="$candidate"
      break
    fi
  fi
done
if [ -z "$REPO_ROOT" ]; then
  echo "❌ Could not find openclaw-skills repo root" >&2
  exit 2
fi

STATE_DIR="$REPO_ROOT/local/state"
mkdir -p "$STATE_DIR"
STATE_FILE="$STATE_DIR/last-check.json"
PREVIOUS_FILE="$STATE_DIR/previous-check.json"
FETCH="$SCRIPT_DIR/fetch_agentwatch.py"
TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT

OW_UPDATE_MIN_SCORE="${OW_UPDATE_MIN_SCORE:-8.2}"
OW_WARN_MIN_SCORE="${OW_WARN_MIN_SCORE:-6.8}"
OW_HOLD_MIN_SCORE="${OW_HOLD_MIN_SCORE:-5.2}"
OW_BLOCK_BELOW="${OW_BLOCK_BELOW:-3.5}"
OW_APPLY_ON_WARN="${OW_APPLY_ON_WARN:-0}"
OW_SKIP_PRERELEASE="${OW_SKIP_PRERELEASE:-1}"

MODE_DRYRUN=0
MODE_APPLY=0
MODE_YES=0
MODE_JSON=0
MODE_QUIET=0

for arg in "$@"; do
  case "$arg" in
    --dry-run-update) MODE_DRYRUN=1 ;;
    --apply)          MODE_APPLY=1 ;;
    --yes|-y)         MODE_YES=1 ;;
    --json)           MODE_JSON=1; MODE_QUIET=1 ;;
    --quiet|-q)       MODE_QUIET=1 ;;
    -h|--help)
      sed -n '2,22p' "$0"; exit 0 ;;
    *)
      echo "Unknown arg: $arg" >&2; exit 64 ;;
  esac
done

# --- 1. Fetch Agent Watch -----------------------------------------------------
if ! python3 "$FETCH" > "$TMP" 2> >(cat >&2); then
  echo "❌ Agent Watch fetch failed. See stderr above." >&2
  exit 2
fi

# --- 2. Pick the candidate version ------------------------------------------
RUNNING_RAW="$(openclaw --version 2>/dev/null || openclaw -V 2>/dev/null || true)"
RUNNING_TAG="$(echo "$RUNNING_RAW" | sed -nE 's/.*\b(20[0-9]{2}\.[0-9]+\.[0-9]+).*/v\1/p' | head -n1)"

CANDIDATE_JSON="$(python3 - "$TMP" "$RUNNING_TAG" "$OW_SKIP_PRERELEASE" <<'PY'
import json, sys
path, running_tag, skip_pre = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
data = json.load(open(path))
versions = data.get("versions", [])

def semver(tag):
    if not tag: return None
    t = tag.lstrip("v")
    parts = t.split(".")
    try:
        return tuple(int(p) for p in parts[:3])
    except ValueError:
        return None

rv = semver(running_tag)

candidates = list(versions)
if skip_pre:
    candidates = [v for v in candidates if not v.get("is_prerelease")]

newer = [v for v in candidates if rv and semver(v.get("tag")) and semver(v.get("tag")) > rv]

if not newer:
    pool = candidates or versions
    pool_sorted = sorted(
        [v for v in pool if v.get("published_at")],
        key=lambda v: v["published_at"],
        reverse=True,
    )
    head = pool_sorted[0] if pool_sorted else (candidates or versions)[0]
else:
    def keyfn(v):
        score = v.get("score")
        return (-(score if isinstance(score, (int, float)) else -1e9), v.get("published_at") or "")
    head = sorted(newer, key=keyfn)[0]

out = {
    "running_tag": running_tag,
    "candidate": head,
    "newer_count": len(newer),
    "total_versions": len(versions),
}
print(json.dumps(out))
PY
)"

RUNNING_TAG_OUT="$(echo "$CANDIDATE_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin)["running_tag"] or "")')"
CANDIDATE_TAG="$(echo "$CANDIDATE_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin)["candidate"]["tag"])')"
CANDIDATE_SCORE="$(echo "$CANDIDATE_JSON" | python3 -c 'import json,sys;d=json.load(sys.stdin)["candidate"];print("" if d.get("score") is None else d["score"])')"
CANDIDATE_GRADE="$(echo "$CANDIDATE_JSON" | python3 -c 'import json,sys;d=json.load(sys.stdin)["candidate"];print(d.get("grade") or "")')"
CANDIDATE_STATE="$(echo "$CANDIDATE_JSON" | python3 -c 'import json,sys;d=json.load(sys.stdin)["candidate"];print(d.get("state") or "")')"
NEWER_COUNT="$(echo "$CANDIDATE_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin)["newer_count"])')"

# --- 3. Decide ---------------------------------------------------------------
DECISION="$(python3 - "$CANDIDATE_SCORE" "$OW_UPDATE_MIN_SCORE" "$OW_WARN_MIN_SCORE" "$OW_HOLD_MIN_SCORE" "$OW_BLOCK_BELOW" "$CANDIDATE_STATE" <<'PY'
import json, sys
score, u, w, h, b, state = sys.argv[1:7]
def f(x):
    try: return float(x)
    except: return None
s = f(score)
if state == "collecting_signal" or s is None:
    print("wait"); sys.exit(0)
if s >= float(u):
    print("update"); sys.exit(0)
if s >= float(w):
    print("warn"); sys.exit(0)
if s >= float(h):
    print("hold"); sys.exit(0)
if s > float(b):
    print("hold"); sys.exit(0)
print("block")
PY
)"

# --- 4. Save state ------------------------------------------------------------
# Rotate the prior last-check into previous-check so cron jobs can diff.
if [ -f "$STATE_FILE" ]; then
  cp "$STATE_FILE" "$PREVIOUS_FILE"
fi
cat > "$STATE_FILE" <<EOF
{
  "fetched_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "running_tag": "${RUNNING_TAG_OUT:-}",
  "candidate_tag": "${CANDIDATE_TAG:-}",
  "candidate_score": ${CANDIDATE_SCORE:-null},
  "candidate_grade": "${CANDIDATE_GRADE:-}",
  "candidate_state": "${CANDIDATE_STATE:-}",
  "decision": "${DECISION:-}"
}
EOF

# --- 5. Output ----------------------------------------------------------------
if [[ "$MODE_JSON" == "1" ]]; then
  cat "$STATE_FILE"
  exit 0
fi

if [[ "$MODE_QUIET" == "1" ]]; then
  printf '%s\n' "$DECISION"
  exit 0
fi

cat <<HDR
OpenClaw release watch
  running  : ${RUNNING_TAG_OUT:-<unknown>}
  latest   : ${CANDIDATE_TAG:-<none>}  (score=${CANDIDATE_SCORE:-n/a}, grade=${CANDIDATE_GRADE:-n/a}, state=${CANDIDATE_STATE:-n/a})
  newer than running: ${NEWER_COUNT}
  decision : ${DECISION}
  thresholds: update>=${OW_UPDATE_MIN_SCORE}  warn>=${OW_WARN_MIN_SCORE}  hold>=${OW_HOLD_MIN_SCORE}  block<${OW_BLOCK_BELOW}
HDR

# --- 6. Optional: dry-run update ---------------------------------------------
if [[ "$MODE_DRYRUN" == "1" ]]; then
  echo
  echo "→ 'openclaw update --dry-run':"
  openclaw update --dry-run || true
fi

# --- 7. Optional: apply -------------------------------------------------------
if [[ "$MODE_APPLY" == "1" ]]; then
  case "$DECISION" in
    update) APPLY_OK=1 ;;
    warn)   [[ "$OW_APPLY_ON_WARN" == "1" ]] && APPLY_OK=1 || APPLY_OK=0 ;;
    *)      APPLY_OK=0 ;;
  esac
  if [[ "$APPLY_OK" == "1" ]]; then
    echo
    echo "→ Applying: openclaw update --no-restart $([[ "$MODE_YES" == "1" ]] && echo --yes)"
    if [[ "$MODE_YES" == "1" ]]; then
      openclaw update --no-restart --yes
    else
      openclaw update --no-restart
    fi
  else
    echo
    echo "⛔ Decision is '${DECISION}' — not applying. Override with OW_APPLY_ON_WARN=1 (warn) or change thresholds."
    exit 1
  fi
fi
