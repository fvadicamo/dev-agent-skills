#!/usr/bin/env bash
# Twenty-four numbered records with five planted defects, each of a different class.
set -euo pipefail
git init -q -b main .
mkdir -p docs/adr
printf '# tidegate\n\nA small webhook relay. Decisions are in [docs/adr](docs/adr/README.md).\n' > README.md
printf '# Architecture decision records\n\n| Record | Status |\n|---|---|\n' > docs/adr/README.md
n=0
for slug in sign-payloads toml-config json-logs sqlite-state retry-limit idempotency-keys drop-xml \
    healthz-endpoint route-prefixes body-size-limit utc-timestamps structured-errors tls-only \
    rate-limits dead-letter-table config-check graceful-shutdown python-311 ruff-linting \
    semver-tags container-image metrics-endpoint secrets-from-files docs-in-repo; do
    n=$((n + 1)); id=$(printf '%04d' "$n"); f="docs/adr/$id-$slug.md"; t=${slug//-/ }
    printf '# %s. %s\n\n## Status\n\naccepted\n\n## Context\n\nWithout a rule on %s, every route behaved differently.\n\n## Decision\n\nWe adopt one rule for %s across all routes.\n\n## Consequences\n\nRoutes behave the same way. Existing routes had to be changed once.\n' \
        "$id" "$t" "$t" "$t" > "$f"
    printf '| [%s](%s-%s.md) | accepted |\n' "$id" "$id" "$slug" >> docs/adr/README.md
done
cd docs/adr
edit() { sed "$1" "$2" > tmp && mv tmp "$2"; }
edit 's/^accepted$/superseded by 0031/' 0006-idempotency-keys.md             # points to nothing
edit 's/^accepted$/Accepted/' 0009-route-prefixes.md                         # second spelling
edit 's/^# 0013\./# 0012./' 0013-tls-only.md; mv 0013-tls-only.md 0012-tls-only.md
edit 's/\[0013\](0013-/[0012](0012-/' README.md                              # 0012 taken twice
edit '/^## Consequences$/,$d' 0017-graceful-shutdown.md                      # section missing
edit '/0021-container-image/d' README.md                                     # not indexed
edit 's/^\(| \[0006\].*\) accepted |$/\1 superseded by 0031 |/' README.md
cd ../..
git add -A && git commit -qm "Initial commit"
