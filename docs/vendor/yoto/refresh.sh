#!/usr/bin/env bash
# Refresh the vendored Yoto developer docs from https://yoto.dev and
# https://github.com/yotoplay. Safe to re-run; overwrites in place.
set -euo pipefail
cd "$(dirname "$0")"

echo "== yoto.dev =="
curl -sfL https://yoto.dev/llms.txt -o llms.txt
curl -sfL https://yoto.dev/openapi.json -o openapi.json
echo "llms.txt, openapi.json"

# Every guide page listed in llms.txt is also served as markdown at <path>.md.
grep -o 'https://yoto\.dev/[^)]*\.md' llms.txt | while read -r url; do
  path="${url#https://yoto.dev/}"
  mkdir -p "$(dirname "$path")"
  curl -sfL "$url" -o "$path" && echo "$path"
done

echo "== github.com/yotoplay =="
python3 - <<'EOF'
import json
import urllib.request
from datetime import date

repos = json.load(
    urllib.request.urlopen(
        "https://api.github.com/orgs/yotoplay/repos?per_page=100&sort=pushed"
    )
)
rows = ["| Repository | Description | Last push |", "|---|---|---|"]
for r in sorted(repos, key=lambda r: r["pushed_at"], reverse=True):
    desc = (r.get("description") or "").replace("|", "\\|")
    rows.append(f"| [{r['name']}]({r['html_url']}) | {desc} | {r['pushed_at'][:10]} |")
with open("github/repos.md", "w") as f:
    f.write(
        "# yotoplay GitHub organization\n\n"
        f"Snapshot of public repositories (https://github.com/yotoplay), fetched {date.today()}.\n\n"
        + "\n".join(rows)
        + "\n"
    )
print("github/repos.md")
EOF

# The readme endpoint resolves the default branch and filename automatically.
for repo in yoto-sdk examples; do
  curl -sfL -H "Accept: application/vnd.github.raw" \
    "https://api.github.com/repos/yotoplay/$repo/readme" \
    -o "github/$repo-README.md" && echo "github/$repo-README.md"
done

echo "done"
