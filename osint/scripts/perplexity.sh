#!/bin/bash
# OpenRouter-backed Perplexity wrapper for OSINT skill.
# Usage: perplexity.sh search "query"       # Sonar search-style answer + citations
#        perplexity.sh sonar "query"        # Sonar answer + citations
#        perplexity.sh deep "query"         # Sonar Deep Research
set -euo pipefail

SKILL_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORKSPACE="$(cd "$SKILL_DIR/../.." && pwd)"

if [ -z "${OPENROUTER_API_KEY:-}" ] && [ -f "$WORKSPACE/scripts/openrouter-api-key.txt" ]; then
  export OPENROUTER_API_KEY
  OPENROUTER_API_KEY="$(head -1 "$WORKSPACE/scripts/openrouter-api-key.txt" | tr -d '\r')"
fi

: "${OPENROUTER_API_KEY:?Set OPENROUTER_API_KEY. Create one at https://openrouter.ai/settings/keys}"

CMD="${1:?Usage: perplexity.sh search|sonar|deep <query>}"
QUERY="${2:?Missing query}"

case "$CMD" in
  search|sonar|deep)
    ;;
  *)
    echo "Unknown command: $CMD (use search|sonar|deep)" >&2
    exit 1
    ;;
esac

python3 - "$CMD" "$QUERY" <<'PY'
import json
import os
import sys
import urllib.error
import urllib.request

cmd = sys.argv[1]
query = sys.argv[2]

sonar_model = os.environ.get("OPENROUTER_MODEL_SONAR", "perplexity/sonar")
search_model = os.environ.get("OPENROUTER_MODEL_SEARCH", sonar_model)
deep_model = os.environ.get("OPENROUTER_MODEL_DEEP", "perplexity/sonar-deep-research")

if cmd == "search":
    model = search_model
    max_tokens = 1800
    system = (
        "You are an OSINT research assistant. Return search-style findings with "
        "source URLs. Prefer primary sources, official profiles, reputable media, "
        "and pages useful for identity disambiguation. Do not speculate."
    )
    prompt = (
        f"Search the web for: {query}\n\n"
        "Return 5-10 concise results. For each result include title/context, "
        "URL, and why it matters. End with a short identity-disambiguation note."
    )
elif cmd == "sonar":
    model = sonar_model
    max_tokens = 2200
    system = (
        "You are an OSINT research assistant. Answer with citations and separate "
        "verified facts from uncertainty. Prefer current, source-grounded context."
    )
    prompt = query
else:
    model = deep_model
    max_tokens = 6000
    system = (
        "You are an OSINT deep research assistant. Produce a structured, cited "
        "research brief. Prioritize verification, source diversity, contradictions, "
        "and follow-up leads. Do not include unsourced personal claims."
    )
    prompt = query

payload = {
    "model": model,
    "messages": [
        {"role": "system", "content": system},
        {"role": "user", "content": prompt},
    ],
    "temperature": 0.2,
    "max_tokens": max_tokens,
}

headers = {
    "Authorization": f"Bearer {os.environ['OPENROUTER_API_KEY']}",
    "Content-Type": "application/json",
}
if os.environ.get("OPENROUTER_HTTP_REFERER"):
    headers["HTTP-Referer"] = os.environ["OPENROUTER_HTTP_REFERER"]
if os.environ.get("OPENROUTER_APP_TITLE"):
    headers["X-Title"] = os.environ["OPENROUTER_APP_TITLE"]
else:
    headers["X-Title"] = "osint-skill"

timeout = int(os.environ.get("OPENROUTER_TIMEOUT", "600" if cmd == "deep" else "180"))
request = urllib.request.Request(
    "https://openrouter.ai/api/v1/chat/completions",
    data=json.dumps(payload).encode("utf-8"),
    headers=headers,
    method="POST",
)

try:
    with urllib.request.urlopen(request, timeout=timeout) as response:
        data = json.loads(response.read().decode("utf-8"))
except urllib.error.HTTPError as exc:
    body = exc.read().decode("utf-8", errors="replace")
    print(f"ERROR: OpenRouter request failed ({exc.code})", file=sys.stderr)
    print(body[:4000], file=sys.stderr)
    sys.exit(1)
except urllib.error.URLError as exc:
    print(f"ERROR: OpenRouter request failed: {exc}", file=sys.stderr)
    sys.exit(1)

if "error" in data:
    print(f"ERROR: {json.dumps(data['error'], ensure_ascii=False)}", file=sys.stderr)
    sys.exit(1)

choices = data.get("choices") or []
if not choices:
    print(json.dumps(data, ensure_ascii=False, indent=2)[:4000])
    sys.exit(0)

message = choices[0].get("message") or {}
content = message.get("content") or ""
if isinstance(content, list):
    content = "\n".join(
        part.get("text", "") if isinstance(part, dict) else str(part)
        for part in content
    )
print(content)

def collect_urls(value):
    urls = []
    if isinstance(value, str):
        urls.append(value)
    elif isinstance(value, dict):
        if isinstance(value.get("url"), str):
            urls.append(value["url"])
        citation = value.get("url_citation")
        if isinstance(citation, dict) and isinstance(citation.get("url"), str):
            urls.append(citation["url"])
        for nested in value.values():
            urls.extend(collect_urls(nested))
    elif isinstance(value, list):
        for item in value:
            urls.extend(collect_urls(item))
    return urls

citations = []
citations.extend(collect_urls(data.get("citations")))
citations.extend(collect_urls(message.get("citations")))
citations.extend(collect_urls(message.get("annotations")))

seen = set()
deduped = []
for citation in citations:
    if citation and citation not in seen:
        seen.add(citation)
        deduped.append(citation)

if deduped:
    limit = 15 if cmd == "deep" else 10
    print("\n--- Sources ---")
    for idx, citation in enumerate(deduped[:limit], 1):
        print(f"{idx}. {citation}")
PY
