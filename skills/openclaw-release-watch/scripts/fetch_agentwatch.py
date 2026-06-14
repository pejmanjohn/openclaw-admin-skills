#!/usr/bin/env python3
"""
Fetch the Agent Watch JSON for OpenClaw and return a list of versions
with stability scores.

Agent Watch endpoint:
  https://agentwatch.aicompass.dev/api/projects/openclaw

Per-version shape (relevant fields):
  {
    "id": 31902,
    "tag_name": "v2026.6.6",
    "name": "openclaw 2026.6.6",
    "published_at": "2026-06-12T11:04:42Z",
    "is_prerelease": false,
    "html_url": "https://github.com/openclaw/openclaw/releases/tag/v2026.6.6",
    "issue_count": 104,
    "stability": {
      "score": 8.5,
      "color": "#52dd52",
      "state": "rated",            # "rated" | "collecting_signal" | ...
      "grade": "Stable",           # "Stable" | "Mostly Stable" | "Mixed" | "Risky" | "Unstable" | "Collecting Signal"
      "breakdown": {
        "ageHours": 51.4,
        "weightedNegSum": 2.91,
        "weightedPosSum": 0,
        "riskIndex": 0.38,
        "baseScore": 8.5,
        ...
      }
    }
  }

This script prints a JSON object to stdout:
  {
    "fetched_at": "...",
    "source": "agentwatch",
    "project": "openclaw",
    "versions": [
      { "tag": "v2026.6.6", "score": 8.5, "grade": "Stable", "state": "rated",
        "published_at": "...", "is_prerelease": false, "html_url": "...",
        "issue_count": 104, "raw": { ...full original version object... } }
    ]
  }
"""

import json
import sys
import urllib.request
import urllib.error
from datetime import datetime, timezone

URL = "https://agentwatch.aicompass.dev/api/projects/openclaw"
TIMEOUT = 20


def fetch(url: str) -> dict:
    req = urllib.request.Request(url, headers={"User-Agent": "openclaw-release-watch/1.0"})
    with urllib.request.urlopen(req, timeout=TIMEOUT) as r:
        return json.loads(r.read().decode("utf-8"))


def normalize(v: dict) -> dict:
    stability = v.get("stability") or {}
    return {
        "tag": v.get("tag_name"),
        "name": v.get("name"),
        "score": stability.get("score"),
        "grade": stability.get("grade"),
        "state": stability.get("state"),
        "published_at": v.get("published_at"),
        "is_prerelease": bool(v.get("is_prerelease")),
        "html_url": v.get("html_url"),
        "issue_count": v.get("issue_count"),
        "raw": v,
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

    project = data.get("project", {}).get("slug", "openclaw")
    versions = [normalize(v) for v in data.get("versions", [])]
    out = {
        "fetched_at": datetime.now(timezone.utc).isoformat(),
        "source": "agentwatch",
        "project": project,
        "versions": versions,
    }
    json.dump(out, sys.stdout, indent=2)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
