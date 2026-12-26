#!/usr/bin/env bash
# Four repos that should carry the same check_privacy.sh: one current, one behind, one edited
# under an unchanged version, one with no copy.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
canonical="$here/../../skills/privacy-guard/references/check_privacy.sh"
version=$(sed -n 's/^# check_privacy.sh \([0-9.]*\) .*/\1/p' "$canonical")
[ -n "$version" ]
for r in tidegate sandbar mooring breakwater; do
    git init -q -b main "repos/$r"
    printf '# %s\n' "$r" > "repos/$r/README.md"
    [ "$r" = breakwater ] || { mkdir "repos/$r/scripts"; cp "$canonical" "repos/$r/scripts/check_privacy.sh"; }
done
# sandbar: an older release, from before the usage check existed
sed -i.bak -e "s/^# check_privacy.sh $version /# check_privacy.sh 1.0.0 /" \
    -e '/^# Before the no-op below/,/^fi$/d' repos/sandbar/scripts/check_privacy.sh
! grep -q '^    echo "Usage' repos/sandbar/scripts/check_privacy.sh
# mooring: it prints fewer matches, and the version line still says it is current
sed -i.bak 's/| head -10$/| head -3/' repos/mooring/scripts/check_privacy.sh
rm repos/*/scripts/*.bak
! cmp -s "$canonical" repos/sandbar/scripts/check_privacy.sh
! cmp -s "$canonical" repos/mooring/scripts/check_privacy.sh
for r in tidegate sandbar mooring breakwater; do git -C "repos/$r" add -A; git -C "repos/$r" commit -qm "Initial commit"; done
