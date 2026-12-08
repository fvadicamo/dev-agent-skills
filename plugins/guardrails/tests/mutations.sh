#!/usr/bin/env bash
# Mutation bench for the git working-tree rule: proves that git-state.sh can say
# no. Each mutation removes ONE guard from a copy of the hook, runs git-state.sh
# against the copy, and asserts that EXACTLY the expected cases go red: the case
# written for that guard must fail, and every other case must keep passing (a
# case that passes beside its guard, because something earlier short-circuits,
# shows up here as an unexpected survivor).
#
#   bash tests/mutations.sh
#
# A mutation whose target string is not found exactly once is itself a failure:
# a mutation that did not apply would "survive" for the wrong reason.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
HOOK="$here/../hooks/guard-destructive.sh"
src=$(cat "$HOOK"; printf x); src=${src%x}
mut=$(mktemp "${TMPDIR:-/tmp}/guard-mutant.XXXXXX") || exit 2
trap 'rm -f "$mut"' EXIT

ok=0; bad=0
mutate() {  # name expected-failing-ids old new
  local name=$1 exp=$2 old=$3 new=$4 rest got
  rest=${src#*"$old"}
  if [[ "$rest" == "$src" || "$rest" == *"$old"* ]]; then
    echo "BAD  $name: target not found exactly once"; bad=$((bad+1)); return
  fi
  # Not ${src/"$old"/"$new"}: bash 3.2 (stock macOS) keeps the quotes of the
  # replacement literally, and bash 5.2 expands & in an unquoted one.
  printf '%s%s%s' "${src%%"$old"*}" "$new" "$rest" > "$mut"
  got=$(GUARD_HOOK="$mut" bash "$here/git-state.sh" | sed -n 's/^FAIL \([^ ]*\).*/\1/p' | sort | tr '\n' ' ')
  exp=$(printf '%s\n' $exp | sort | tr '\n' ' ')
  if [[ "$got" == "$exp" ]]; then ok=$((ok+1)); printf 'ok   %-14s kills: %s\n' "$name" "$got"
  else bad=$((bad+1)); printf 'BAD  %-14s expected: %s got: %s\n' "$name" "$exp" "$got"; fi
}

mutate state-wt    "c5 c6a c6b c11b c42b" \
  'if ! GIT_OPTIONAL_LOCKS=0 git -C "$dir" diff --quiet' 'if false && ! GIT_OPTIONAL_LOCKS=0 git -C "$dir" diff --quiet'
mutate state-index "c8" \
  'if ! GIT_OPTIONAL_LOCKS=0 git -C "$dir" diff --cached' 'if false && ! GIT_OPTIONAL_LOCKS=0 git -C "$dir" diff --cached'
mutate state-off   "c5 c6a c6b c8 c11b c9 c15 c33 c42b" \
  'paths_clean "$dirP" "${paths[@]}" || return 1' ':'
mutate verb        "c7a c7b c27 c28 c35 c41 c42 c50" \
  'reset|clean)  GIT_WT_WHY="git $kind outside a disposable tree always asks"; return 1 ;;' 'reset|clean) continue ;;'
mutate disposable  "c2 c3 c3b c47" \
  'if [[ $sure == 1 ]] && is_disposable_dir "$dirP"; then continue; fi' ':'
mutate toplevel    "c27" \
  'top=$(GIT_OPTIONAL_LOCKS=0 git -C "$1" rev-parse --show-toplevel 2>/dev/null) || top=$1' 'top=$1'
mutate sure        "c35 c41 c42 c50" \
  'if [[ $sure == 1 ]] && is_disposable_dir' 'if [[ $sure == $sure ]] && is_disposable_dir'
mutate raw-count   "c13 c25 c26 c43 c44 c48" \
  '$raw_count -gt $d_lex' '$raw_count -gt 99'
mutate assume      "c9" \
  "grep -q '^[a-zS]'" "grep -q '^NO-MATCH'"
mutate filter      "c33" \
  "awk 'NR%3==0 && \$0!=\"unspecified\"{f=1} END{exit !f}'" "awk 'END{exit 1}'"
mutate other-git   "c10" \
  '[[ $other_git == 1 ]] &&' '[[ $other_git == 99 ]] &&'
mutate subshell    "c12b" \
  '$sub_seen == 1 ||' '$sub_seen == 99 ||'
mutate compound    "c19" \
  '$compound == 1 ||' '$compound == 99 ||'
mutate cd-before   "c18" \
  "case \"\$sep\" in START|';'|NL) ;; *) cond_cd=1 ;; esac" ':'
mutate cd-after    "c17 c20" \
  "case \"\$sep\" in ';'|NL|'&&') ;; *) cond_cd=1 ;; esac" ':'
mutate cd-exists   "c30" \
  'if [[ -n "$A" && "$A" == "$B" ]]; then dirL=$L; dirP=$A; known=1; else known=0; fi' 'dirL=$L; dirP=$L; known=1'
mutate cd-logical  "c30" \
  '[[ -n "$A" && "$A" == "$B" ]]' '[[ -n "$A" ]]'
mutate lexical     "c29" \
  'L=$(lexnorm "$dirL/$t")' 'L=$(lexnorm "$dirP/$t")'
mutate git-vars    "c31 c32 c45 c49" \
  'GIT_[A-Za-z_]*|CDPATH*|cdpath*) known=0 ;;' 'NO-MATCH) known=0 ;;'
mutate builtin-cd  "c21" \
  'case "${w[1]-}" in cd|pushd|popd|chdir) cd_seen=1; known=0; continue ;; esac ;;' ': ;;'
mutate auto-cd     "c22" \
  'if [[ "${w[0]}" != *"$DYN"* ]] && {' 'if false && {'
mutate eval        "c34b" \
  'eval|repeat) cd_seen=1; known=0; continue ;;' 'NO-MATCH) ;;'
mutate source      "c23b" \
  '      source|.)' '      NO-MATCH)'
mutate literal     "c15" \
  '[[ -z "$p" || "$p" == *"$DYN"* ]] &&' '[[ -z "$p" ]] &&'
mutate unsafe      "c24" \
  'UNSAFE) GIT_WT_WHY="the command uses command/process substitution or an unterminated quote"; return 1 ;;' 'UNSAFE) continue ;;'

mutate if-cond     "c38 c39 c40 c41" \
  'if|while|until) compound=1; w=("${w[@]:1}") ;;' 'if|while|until) compound=1; break ;;'
mutate precommand  "c42b" \
  'noglob|nocorrect) w=("${w[@]:1}") ;;' 'NO-MATCH) ;;'
mutate raw-cont    "c43 c48" \
  "local raw=\${cmd_raw//\$'\\\\\\n'/}" 'local raw=$cmd_raw'
mutate raw-quotes  "c25 c44" \
  "raw=\${raw//\\\"/}; raw=\${raw//\\'/}" ':'
mutate var-names   "c45" \
  'GIT_[A-Za-z_]*|CDPATH*|cdpath*) known=0 ;;' 'GIT_[A-Za-z_]*=*|CDPATH=*|cdpath*) known=0 ;;'
mutate venv        "c46" \
  '*/bin/activate|bin/activate) [[ ${#w[@]} -eq 2 ]] && { sure=0; continue; } ;;' 'NO-MATCH) ;;'
mutate venv-sure   "c50" \
  '&& { sure=0; continue; } ;;' '&& continue ;;'
mutate zsh-cdpath  "c49" \
  'CDPATH*|cdpath*) known=0' 'CDPATH*) known=0'
mutate safe-words  "c47" \
  '|sleep|wait|export|unset|set) ;;' '|sleep|wait) ;;'

echo "mutations.sh  killed-as-expected=$ok  wrong=$bad"
[[ $bad -eq 0 ]]
