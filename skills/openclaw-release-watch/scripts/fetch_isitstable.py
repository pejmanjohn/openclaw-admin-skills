#!/usr/bin/env python3
"""
Fetch the IsItStable JSON for OpenClaw and return a list of versions
with stability scores and per-issue evidence.

IsItStable endpoint:
  https://isitstable.iclaw.digital/api/public

Returns a single package (openclaw) on each call. Per-release shape (relevant
fields):
  {
    "tag": "v2026.6.6",
    "publishedAt": "2026-06-12T11:04:42Z",
    "url": "https://github.com/openclaw/openclaw/releases/tag/v2026.6.6",
    "score": 9.4,
    "band": "solid",                  # "solid" | "ok" | "caution" | "weak" | "skip" | "wait"
    "status": "eligible",             # "eligible" | "skip-cve" | ...
    "recommended": true,
    "reason": "latest — stood 2.3d with no hotfix, 2 betas baked, net-fixing visible bugs",
    "negativeIssues": 1286,
    "positiveIssues": 0,
    "totalAttributedIssues": 3541,
    "scoredAt": "2026-06-14T18:20:42.022Z",
    "issues": [
      { "number": 90378, "title": "...", "state": "open", "severity": "critical",
        "scope": "broad", "hasWorkaround": true, "confidence": 0.9,
        "surface": { "label": "WebChat", "icon": "webchat" } | null,
        ... }
    ]
  }

Hard gate: any release with `status: "skip-cve"` must NEVER be installed, no
matter the score. The `band: "skip"` is similarly a hard stop but the
distinction matters for the reason string.

This script prints a JSON object to stdout:
  {
    "fetched_at": "...",
    "source": "isitstable",
    "project": "openclaw",
    "versions": [
      { "tag": "v2026.6.6", "score": 9.4, "band": "solid", "status": "eligible",
        "reason": "...", "recommended": true, "negative_issues": 1286,
        "positive_issues": 0, "total_attributed_issues": 3541,
        "published_at": "...", "html_url": "...",
        "raw": { ...full original release object... } }
    ]
  }
"""

import json
import sys
import urllib.request
import urllib.error
from datetime import datetime, timezone

URL = "https://isitstable.iclaw.digital/api/public"
TIMEOUT = 20


def fetch(url: str) -> dict:
    req = urllib.request.Request(url, headers={"User-Agent": "openclaw-release-watch/1.0"})
    with urllib.request.urlopen(req, timeout=TIMEOUT) as r:
        return json.loads(r.read().decode("utf-8"))


def normalize(r: dict) -> dict:
    return {
        "tag": r.get("tag"),
        "name": r.get("tag"),
        "score": r.get("score"),
        "grade": r.get("band"),                       # we call it "grade" to match agentwatch vocabulary
        "state": r.get("status"),                     # eligible | skip-cve | ...
        "reason": r.get("reason"),
        "recommended": r.get("recommended"),
        "negative_issues": r.get("negativeIssues"),
        "positive_issues": r.get("positiveIssues"),
        "total_attributed_issues": r.get("totalAttributedIssues"),
        "published_at": r.get("publishedAt"),
        "html_url": r.get("url"),
        # The full issues array is intentionally not normalized into the state
        # file (state/last-check.json would balloon). It lives in `raw` for
        # downstream consumers that want per-issue evidence.
        "raw": r,
    }


def main() -> int:
    try:
        data = fetch(URL)
    except urllib.error.HTTPError as e:
        print(json.dumps({"error": f"http_{e.code}", "url": URL}), file=sys.stderr)
        return 2
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        print(json.dumps({"error": "fetch_failed", "detail": str(e), "url": URL}), file=sys.stderr)
        return 3

    repo = data.get("repo", "openclaw/openclaw")
    versions = [normalize(r) for r in data.get("releases", [])]
    out = {
        "fetched_at": datetime.now(timezone.utc).isoformat(),
        "source": "isitstable",
        "project": repo.split("/")[-1],
        "repo": repo,
        "versions": versions,
    }
    json.dump(out, sys.stdout, indent=2)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
