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
# Sources (multi-source, conservative default):
#   - Agent Watch: https://agentwatch.aicompass.dev/api/projects/openclaw
#   - IsItStable:  https://isitstable.iclaw.digital/api/public
# The default scoring mode takes the MIN of the two scores (conservative).
# Override with OW_SCORING_MODE=conservative|average|max
#
# Override thresholds (env):
#   OW_UPDATE_MIN_SCORE   default 8.2
#   OW_WARN_MIN_SCORE     default 6.8
#   OW_HOLD_MIN_SCORE     default 5.2
#   OW_BLOCK_BELOW        default 3.5
#   OW_APPLY_ON_WARN      default 0    (1 = --apply will also apply on 'warn')
#   OW_SKIP_PRERELEASE    default 1    (skip beta/rc/dev tags)
#   OW_SCORING_MODE       default conservative  (conservative|average|max)
#   OW_OW_DISABLE_ISITSTABLE  default 0  (1 = use Agent Watch only)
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
FETCH_AW="$SCRIPT_DIR/fetch_agentwatch.py"
FETCH_IS="$SCRIPT_DIR/fetch_isitstable.py"
TMP_AW="$(mktemp)"
TMP_IS="$(mktemp)"
trap 'rm -f "$TMP_AW" "$TMP_IS"' EXIT

OW_UPDATE_MIN_SCORE="${OW_UPDATE_MIN_SCORE:-8.2}"
OW_WARN_MIN_SCORE="${OW_WARN_MIN_SCORE:-6.8}"
OW_HOLD_MIN_SCORE="${OW_HOLD_MIN_SCORE:-5.2}"
OW_BLOCK_BELOW="${OW_BLOCK_BELOW:-3.5}"
OW_APPLY_ON_WARN="${OW_APPLY_ON_WARN:-0}"
OW_SKIP_PRERELEASE="${OW_SKIP_PRERELEASE:-1}"
OW_SCORING_MODE="${OW_SCORING_MODE:-conservative}"
OW_OW_DISABLE_ISITSTABLE="${OW_OW_DISABLE_ISITSTABLE:-0}"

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

# --- 1. Fetch Agent Watch ----------------------------------------------------
if ! python3 "$FETCH_AW" > "$TMP_AW" 2> >(cat >&2); then
  echo "❌ Agent Watch fetch failed. See stderr above." >&2
  exit 2
fi

# --- 2. Fetch IsItStable (best-effort) ---------------------------------------
ISITSTABLE_OK=0
ISITSTABLE_ERR=""
if [[ "$OW_OW_DISABLE_ISITSTABLE" == "1" ]]; then
  ISITSTABLE_ERR="disabled by OW_OW_DISABLE_ISITSTABLE=1"
else
  if python3 "$FETCH_IS" > "$TMP_IS" 2> >(cat >&2); then
    ISITSTABLE_OK=1
  else
    ISITSTABLE_ERR="fetch failed (see stderr above); falling back to Agent Watch only"
  fi
fi

# --- 3. Pick the candidate version ------------------------------------------
RUNNING_RAW="$(openclaw --version 2>/dev/null || openclaw -V 2>/dev/null || true)"
RUNNING_TAG="$(echo "$RUNNING_RAW" | sed -nE 's/.*\b(20[0-9]{2}\.[0-9]+\.[0-9]+).*/v\1/p' | head -n1)"

CANDIDATE_JSON="$(python3 - "$TMP_AW" "$TMP_IS" "$ISITSTABLE_OK" "$RUNNING_TAG" "$OW_SKIP_PRERELEASE" "$OW_SCORING_MODE" <<'PY'
import json, sys
path_aw, path_is, is_ok, running_tag, skip_pre, mode = sys.argv[1:7]
skip_pre = skip_pre == "1"
aw = json.load(open(path_aw))
is_data = json.load(open(path_is)) if is_ok == "1" else None

def semver(tag):
    if not tag: return None
    t = tag.lstrip("v")
    parts = t.split(".")
    try:
        return tuple(int(p) for p in parts[:3])
    except ValueError:
        return None

rv = semver(running_tag)

# --- Build per-tag combined view ---
def filter_pre(versions):
    return [v for v in versions if not (skip_pre and v.get("is_prerelease"))]

aw_versions = filter_pre(aw.get("versions", []))
is_versions = filter_pre(is_data.get("versions", [])) if is_data else []

# Index by tag
def by_tag(versions):
    out = {}
    for v in versions:
        t = v.get("tag")
        if t:
            out[t] = v
    return out

aw_by = by_tag(aw_versions)
is_by = by_tag(is_versions)

# Candidate set = union of tags
all_tags = sorted(set(aw_by) | set(is_by), key=lambda t: semver(t) or (0,))

def combine(aw_score, is_score, mode):
    vals = [s for s in (aw_score, is_score) if isinstance(s, (int, float))]
    if not vals:
        return None
    if mode == "average" and len(vals) == 2:
        return round((vals[0] + vals[1]) / 2, 2)
    if mode == "max":
        return max(vals)
    # conservative: min
    return min(vals)

# Hard gate: any release with isitstable status="skip-cve" must NEVER be installed
# regardless of combined score. (Agent Watch does not surface CVE status.)
def is_cve_blocked(tag):
    v = is_by.get(tag)
    if v and v.get("state") == "skip-cve":
        return True, v.get("reason", "known CVE")
    return False, None

# Pick candidate: highest-scoring non-prerelease release strictly newer than running
def newer(versions):
    return [v for v in versions if rv and semver(v.get("tag")) and semver(v.get("tag")) > rv]

newer_aw = newer(aw_versions)
newer_is = newer(is_versions)
newer_tags = set(v.get("tag") for v in newer_aw) | set(v.get("tag") for v in newer_is)

def keyfn(tag):
    aw_v = aw_by.get(tag, {})
    is_v = is_by.get(tag, {})
    score = combine(aw_v.get("score"), is_v.get("score"), mode)
    pub = aw_v.get("published_at") or is_v.get("published_at") or ""
    return (-(score if isinstance(score, (int, float)) else -1e9), pub)

if newer_tags:
    head_tag = sorted(newer_tags, key=keyfn)[0]
    head_aw = aw_by.get(head_tag, {})
    head_is = is_by.get(head_tag, {})
    pool = "newer-than-running"
else:
    # Fallback: most recent release across both sources
    def pub(v):
        return v.get("published_at") or v.get("publishedAt") or ""
    candidates = []
    for v in aw_versions + is_versions:
        if v.get("tag"):
            candidates.append(v)
    candidates.sort(key=lambda v: pub(v), reverse=True)
    if candidates:
        head_tag = candidates[0]["tag"]
        head_aw = aw_by.get(head_tag, {})
        head_is = is_by.get(head_tag, {})
        pool = "fallback-most-recent"
    else:
        head_tag = None
        head_aw = {}
        head_is = {}
        pool = "empty"

if head_tag:
    combined_score = combine(head_aw.get("score"), head_is.get("score"), mode)
    cve_blocked, cve_reason = is_cve_blocked(head_tag)
else:
    combined_score = None
    cve_blocked, cve_reason = False, None

out = {
    "running_tag": running_tag,
    "candidate_tag": head_tag,
    "agentwatch": {
        "score": head_aw.get("score"),
        "grade": head_aw.get("grade"),
        "state": head_aw.get("state"),
    },
    "isitstable": {
        "score": head_is.get("score"),
        "band": head_is.get("grade"),  # we mapped band -> grade
        "state": head_is.get("state"),
        "reason": head_is.get("reason"),
        "recommended": head_is.get("recommended"),
    } if head_is else None,
    "combined_score": combined_score,
    "scoring_mode": mode,
    "cve_blocked": bool(cve_blocked),
    "cve_reason": cve_reason,
    "newer_count": len(newer_tags),
    "pool": pool,
}
print(json.dumps(out))
PY
)"

RUNNING_TAG_OUT="$(echo "$CANDIDATE_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin)["running_tag"] or "")')"
CANDIDATE_TAG="$(echo "$CANDIDATE_JSON" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["candidate_tag"] or "")')"
CANDIDATE_SCORE="$(echo "$CANDIDATE_JSON" | python3 -c 'import json,sys;d=json.load(sys.stdin);print("" if d["combined_score"] is None else d["combined_score"])')"
AW_GRADE="$(echo "$CANDIDATE_JSON" | python3 -c 'import json,sys;d=json.load(sys.stdin);print((d.get("agentwatch") or {}).get("grade") or "")')"
AW_SCORE="$(echo "$CANDIDATE_JSON" | python3 -c 'import json,sys;d=json.load(sys.stdin);v=(d.get("agentwatch") or {}).get("score");print("" if v is None else v)')"
IS_SCORE="$(echo "$CANDIDATE_JSON" | python3 -c 'import json,sys;d=json.load(sys.stdin);v=((d.get("isitstable") or {}).get("score"));print("" if v is None else v)')"
IS_BAND="$(echo "$CANDIDATE_JSON" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(((d.get("isitstable") or {}).get("band")) or "")')"
IS_REASON="$(echo "$CANDIDATE_JSON" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(((d.get("isitstable") or {}).get("reason")) or "")')"
CVE_BLOCKED="$(echo "$CANDIDATE_JSON" | python3 -c 'import json,sys;d=json.load(sys.stdin);print("1" if d.get("cve_blocked") else "0")')"
NEWER_COUNT="$(echo "$CANDIDATE_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin)["newer_count"])')"
POOL="$(echo "$CANDIDATE_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin)["pool"])')"

# --- 4. Decide ---------------------------------------------------------------
DECISION="$(python3 - "$CANDIDATE_SCORE" "$OW_UPDATE_MIN_SCORE" "$OW_WARN_MIN_SCORE" "$OW_HOLD_MIN_SCORE" "$OW_BLOCK_BELOW" "$CVE_BLOCKED" "$ISITSTABLE_OK" "$ISITSTABLE_ERR" <<'PY'
import json, sys
score, u, w, h, b, cve, is_ok, is_err = sys.argv[1:9]
def f(x):
    try: return float(x)
    except: return None
s = f(score)

# Hard gate: CVE-blocked releases can never be installed, regardless of score
if cve == "1":
    print("block"); sys.exit(0)

if s is None:
    # No numeric score at all (one source down, the other has no score)
    # Treat as wait rather than update — better to retry next tick than auto-install blind
    if is_ok == "0":
        print("wait"); sys.exit(0)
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

# --- 5. Save state ------------------------------------------------------------
if [ -f "$STATE_FILE" ]; then
  cp "$STATE_FILE" "$PREVIOUS_FILE"
fi
cat > "$STATE_FILE" <<EOF
{
  "fetched_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "running_tag": "${RUNNING_TAG_OUT:-}",
  "candidate_tag": "${CANDIDATE_TAG:-}",
  "combined_score": ${CANDIDATE_SCORE:-null},
  "decision": "${DECISION:-}",
  "scoring_mode": "${OW_SCORING_MODE}",
  "cve_blocked": $([ "$CVE_BLOCKED" = "1" ] && echo true || echo false),
  "agentwatch": { "score": ${AW_SCORE:-null}, "grade": "${AW_GRADE:-}" },
  "isitstable": { "score": ${IS_SCORE:-null}, "band": "${IS_BAND:-}", "reason": "$(echo "$IS_REASON" | sed 's/"/\\"/g')" },
  "pool": "${POOL}",
  "newer_count": ${NEWER_COUNT},
  "isitstable_source": $([ "$ISITSTABLE_OK" = "1" ] && echo '"ok"' || echo "null"),
  "isitstable_error": $([ "$ISITSTABLE_OK" = "1" ] && echo 'null' || echo "\"$(echo "$ISITSTABLE_ERR" | sed 's/"/\\"/g')\"")
}
EOF

# --- 6. Output ----------------------------------------------------------------
if [[ "$MODE_JSON" == "1" ]]; then
  cat "$STATE_FILE"
  exit 0
fi

if [[ "$MODE_QUIET" == "1" ]]; then
  printf '%s\n' "$DECISION"
  exit 0
fi

cat <<HDR
OpenClaw release watch (multi-source)
  source          : agentwatch + isitstable (mode=${OW_SCORING_MODE})
  running         : ${RUNNING_TAG_OUT:-<unknown>}
  latest          : ${CANDIDATE_TAG:-<none>}
  agentwatch      : score=${AW_SCORE:-n/a} (grade=${AW_GRADE:-n/a})
  isitstable      : score=${IS_SCORE:-n/a} (band=${IS_BAND:-n/a})
  combined score  : ${CANDIDATE_SCORE:-n/a} (${OW_SCORING_MODE} of both sources)
  isitstable says : ${IS_REASON:-<n/a>}
  cve-blocked     : ${CVE_BLOCKED}
  newer than running: ${NEWER_COUNT}   pool: ${POOL}
  decision        : ${DECISION}
  thresholds      : update>=${OW_UPDATE_MIN_SCORE}  warn>=${OW_WARN_MIN_SCORE}  hold>=${OW_HOLD_MIN_SCORE}  block<${OW_BLOCK_BELOW}
HDR

# --- 7. Optional: dry-run update ---------------------------------------------
if [[ "$MODE_DRYRUN" == "1" ]]; then
  echo
  echo "→ 'openclaw update --dry-run':"
  openclaw update --dry-run || true
fi

# --- 8. Optional: apply -------------------------------------------------------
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
