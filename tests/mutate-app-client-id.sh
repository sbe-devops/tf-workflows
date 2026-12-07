#!/usr/bin/env bash
#
# Mutants for tests/app-client-id.sh: each breaks one property in a COPY of the repo, and the
# test must then fail. A mutant whose anchor matches nothing changes no line; that is a
# harness defect, never a kill, so it fails this script too (a half-applied mutant that
# crashes the test would otherwise count as caught).

set -euo pipefail
cd "$(dirname "$0")/.."

killed=0
survived=0
defects=0

mutant() { # <label> <workflow> <python-literal old> <python-literal new>
  local label="$1" wf="$2" old="$3" new="$4" work
  work="$(mktemp -d)"
  cp -R .github tests "$work/"
  if ! python3 - "$work/.github/workflows/$wf.yml" "$old" "$new" <<'EOF'
import sys
p, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p).read()
if s.count(old) != 1:
    sys.exit("anchor matched %d times" % s.count(old))
open(p, "w").write(s.replace(old, new))
EOF
  then
    printf '  ⚠️  %-55s HARNESS DEFECT (anchor)\n' "$label"
    defects=$((defects + 1))
  elif (cd "$work" && bash tests/app-client-id.sh >/dev/null 2>&1); then
    printf '  🔴 %-55s SURVIVED\n' "$label"
    survived=$((survived + 1))
  else
    printf '  ✅ %-55s killed\n' "$label"
    killed=$((killed + 1))
  fi
  rm -rf "$work"
}

# shellcheck disable=SC2016  # the ${…} below is workflow text, not shell expansion
mutant "M1 both-set refusal removed (tf-plan)" tf-plan \
  'if [ -n "${APP_ID:-}" ] && [ -n "${CLIENT_ID:-}" ]; then' \
  'if false; then'
# shellcheck disable=SC2016
mutant "M2 deprecated app-id key restored (tf-apply)" tf-apply \
  '          client-id: ${{ inputs.client_id || inputs.app_id }}' \
  '          app-id: ${{ inputs.app_id }}'
mutant "M3 client_id dropped from the token if (tf-destroy)" tf-destroy \
  "if: (env.APP_ID != '' || env.CLIENT_ID != '')" \
  "if: env.APP_ID != ''"
mutant "M4 Client ID shape check loosened (tf-plan)" tf-plan \
  '^Iv[0-9A-Za-z.]+$' \
  '^.+$'
# shellcheck disable=SC2016
mutant "M5 refusal step renamed, so it is not found (tf-apply)" tf-apply \
  '      - name: Refuse app_id and client_id together' \
  '      - name: Check the app inputs'
# shellcheck disable=SC2016
mutant "M6 CLIENT_ID never reaches the job env (tf-destroy)" tf-destroy \
  '      CLIENT_ID: ${{ inputs.client_id }}' \
  '      CLIENT_ID: ""'

echo
echo "mutate-app-client-id: ran $((killed + survived + defects)), killed $killed, survived $survived, harness defects $defects"
[ "$survived" -eq 0 ] && [ "$defects" -eq 0 ]
