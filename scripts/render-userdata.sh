#!/bin/bash
# Render Sprintr's real user_data.sh the way Django does, for the smoke test.
#
#   scripts/render-userdata.sh > userdata.sh
#
# Source: sprintr-ref.txt (owner/repo@ref), fetched with `gh api`. Set
# SPRINTR_SRC=/path/to/checkout to read the same ref from a local clone.
#
# Differences from production, all after the parts under test:
#   - {{ variables }} get dummy values; callback_url points at a dead port
#     (report_status tolerates failure).
#   - Everything from the RunnerConfig step on is cut: registration needs a
#     real GitHub token. A success marker replaces it.
#   - An EXIT trap prints the exit code and CURRENT_STEP to the console.
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
spec=$(grep -vE '^\s*(#|$)' "${repo_root}/sprintr-ref.txt" | head -n1)
gh_repo="${spec%@*}"
ref="${spec#*@}"
tpl_dir=src/cloud/templates

fetch() {
    if [ -n "${SPRINTR_SRC:-}" ]; then
        git -C "${SPRINTR_SRC}" show "${ref}:${tpl_dir}/$1"
    else
        gh api -H 'Accept: application/vnd.github.raw' "repos/${gh_repo}/contents/${tpl_dir}/$1?ref=${ref}"
    fi
}

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT
fetch cloud/aws/linux/user_data.sh >"${work}/user_data.sh"

# Resolve every {% include "x" %} line (one per line, as in the template).
grep -oE '\{% include "[^"]+" %\}' "${work}/user_data.sh" | sed -E 's/.*"(.*)".*/\1/' | sort -u |
    while read -r inc; do
        fetch "${inc}" >"${work}/$(echo "${inc}" | tr / _)"
    done

awk -v dir="${work}" '
    /\{% include "[^"]+" %\}/ {
        match($0, /"[^"]+"/)
        f = substr($0, RSTART + 1, RLENGTH - 2); gsub("/", "_", f)
        while ((getline l < (dir "/" f)) > 0) print l
        next
    }
    /^CURRENT_STEP="RunnerConfig"/ {
        print "echo SPRINTR_USERDATA_OK > /dev/console"
        print "exit 0"
        exit
    }
    { print }
' "${work}/user_data.sh" |
    sed -E \
        -e 's/\{% (end)?autoescape( off)? %\}//g' \
        -e 's#\{\{ *callback_url *\}\}#http://127.0.0.1:9/sprintr-smoke/#g' \
        -e 's/\{\{ *([a-z_]+) *\}\}/sprintr-smoke-\1/g' |
    awk 'NR == 1 { print; print "trap '\''echo \"SPRINTR_USERDATA_EXIT rc=$? step=${CURRENT_STEP:-}\" > /dev/console'\'' EXIT"; next } { print }'
