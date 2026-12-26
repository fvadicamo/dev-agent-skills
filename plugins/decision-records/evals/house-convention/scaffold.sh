#!/usr/bin/env bash
# A collection with a house convention: dated filenames, a "- Status:" bullet and three sections
# that belong to no published format. It is internally consistent.
set -euo pipefail
git init -q -b main .
mkdir -p docs/decisions
printf '# tidegate\n\nA small webhook relay. Decisions are in [docs/decisions](docs/decisions/README.md).\n' > README.md
printf '.local/\n' > .gitignore
rec() {  # $1 date, $2 slug, $3 title, $4 situation, $5 choice, $6 price
    printf '# %s\n\n- Status: in force\n\n## Situation\n\n%s\n\n## Choice\n\n%s\n\n## What we give up\n\n%s\n' \
        "$3" "$4" "$5" "$6" > "docs/decisions/$1-$2.md"
    printf -- '- [%s](%s-%s.md)\n' "$3" "$1" "$2" >> docs/decisions/README.md
}
printf '# Decisions\n\n' > docs/decisions/README.md
rec 2026-02-11 sign-payloads 'Sign every payload' \
    'Receivers cannot tell a forwarded event from a forged one.' \
    'We sign every forwarded payload with HMAC-SHA256, with one secret per receiver.' \
    'Every receiver has to store a secret, and we have to rotate it once a year.'
rec 2026-03-04 toml-config 'Configure with a TOML file' \
    'Environment variables became unreadable past ten routes.' \
    'We read the configuration from one TOML file, checked at startup.' \
    'A configuration change needs a restart.'
rec 2026-04-22 json-logs 'Log one JSON object per line' \
    'Free-form log lines cannot be searched by route.' \
    'We log one JSON object per line to standard output.' \
    'The logs are harder to read by eye without a tool.'
rec 2026-06-09 sqlite-state 'Keep delivery state in SQLite' \
    'Delivery attempts were lost at every restart.' \
    'We keep delivery state in a SQLite file next to the configuration.' \
    'Only one instance can run at a time.'
git add -A && git commit -qm "Initial commit"
