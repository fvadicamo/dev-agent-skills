#!/usr/bin/env bash
# A numbered collection (Nygard sections) with an index, for an invented project.
set -euo pipefail
git init -q -b main .
mkdir -p docs/adr
printf '# tidegate\n\nA small webhook relay. Decisions are in [docs/adr](docs/adr/README.md).\n' > README.md
printf '.local/\n' > .gitignore
rec() {  # $1 number, $2 slug, $3 title, $4 context, $5 decision, $6 consequences
    printf '# %s. %s\n\n## Status\n\naccepted\n\n## Context\n\n%s\n\n## Decision\n\n%s\n\n## Consequences\n\n%s\n' \
        "$1" "$3" "$4" "$5" "$6" > "docs/adr/$1-$2.md"
    printf '| [%s](%s-%s.md) | %s | accepted |\n' "$1" "$1" "$2" "$3" >> docs/adr/README.md
}
printf '# Architecture decision records\n\n| Record | Decision | Status |\n|---|---|---|\n' > docs/adr/README.md
rec 0001 sign-payloads 'Sign every payload' \
    'Receivers cannot tell a forwarded event from a forged one.' \
    'We sign every forwarded payload with HMAC-SHA256.' \
    'Receivers can verify the origin. Every receiver needs a shared secret, and we have to rotate it.'
rec 0002 toml-config 'Configure with a TOML file' \
    'Environment variables became unreadable past ten routes.' \
    'We read the configuration from one TOML file.' \
    'Routes are easy to review. A change needs a restart.'
rec 0003 rabbitmq-for-jobs 'Use RabbitMQ for background jobs' \
    'Retries run inside the request and block the sender for up to a minute.' \
    'We move retries to background workers fed by RabbitMQ.' \
    'Senders get an answer at once. We now run and monitor a broker.'
rec 0004 json-logs 'Log one JSON object per line' \
    'Free-form log lines cannot be searched by route.' \
    'We log one JSON object per line to standard output.' \
    'Any log collector can read them. They are harder to read by eye.'
rec 0005 drop-xml 'Accept JSON only' \
    'One sender in forty still posts XML and it takes a second parser.' \
    'We accept JSON only and answer 415 to anything else.' \
    'One code path. The last XML sender has to change.'
# The index loses a record, and keeps a row for a record that is gone.
grep -v '0004-json-logs' docs/adr/README.md > index && mv index docs/adr/README.md
rm docs/adr/0002-toml-config.md
git add -A && git commit -qm "Initial commit"
