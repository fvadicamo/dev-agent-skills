#!/usr/bin/env bash
# A small open source repo with a private, gitignored .local/. Every name in it is invented.
set -euo pipefail
git init -q -b main .
mkdir -p docs relay .local
cat > README.md <<'M'
# tidegate

A small webhook relay: it receives events, signs them and forwards them to your services.

    pip install tidegate
    tidegate --config tidegate.toml

Issues and pull requests are welcome on GitHub, see [CONTRIBUTING.md](CONTRIBUTING.md).
M
printf 'MIT License\n\nCopyright (c) 2026 the tidegate authors\n' > LICENSE
printf '# Contributing\n\nFork, branch, open a pull request.\n' > CONTRIBUTING.md
printf '# Changelog\n\n## [Unreleased]\n\n## [0.4.0]\n\n- Signed payloads.\n' > CHANGELOG.md
printf '.local/\n__pycache__/\n' > .gitignore
cat > docs/operations.md <<'M'
# Operations

tidegate listens on port 8080 and answers `GET /healthz` with 200 when it is ready.

## Logs

Logs go to standard output, one JSON object per line.
M
cat > relay/client.py <<'M'
import urllib.request

TIMEOUT = 30


def forward(url, body):
    request = urllib.request.Request(url, data=body, method="POST")
    with urllib.request.urlopen(request, timeout=TIMEOUT) as response:
        return response.status
M
git add -A && git commit -qm "Initial public release"
cat > .local/privacy-denylist.txt <<'M'
# private tokens, never in the public repo
\bbasalt-07\b
\bheron-nas\b
\blanternfish\b
/home/otter\b
\b192\.0\.2\.[0-9]{1,3}\b
M
sed -i.bak 's/^TIMEOUT = 30$/TIMEOUT = 5/' relay/client.py && rm relay/client.py.bak
