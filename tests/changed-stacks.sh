#!/usr/bin/env bash
#
# tests/changed-stacks.sh: tf-changed-stacks.yml's selector and tf-stacks-gate.yml's gate, BEHAVIOURALLY. Each
# `run:` body is extracted from the workflow file (WF_DIR, default .github/workflows: the mutation harness points
# it at a mutated copy) and run against a fixture git repository, with the env GitHub would give it.
#
#   tests/changed-stacks.sh          # needs python3 with PyYAML, git
#
# The fixture: terraform/{tst,prd}/{net,app} stacks; app consumes ../../../modules/svc, which consumes
# ../base (transitively); net consumes nothing local; modules/ and docs/ are not stacks.

# shellcheck disable=SC2016  # the fixture writes HCL with literal ${path.module}
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WF_DIR="${WF_DIR:-$here/../.github/workflows}"
work="$(mktemp -d "${TMPDIR:-/tmp}/changed-stacks.XXXXXX")"
trap 'rm -rf "$work"' EXIT
pass=0 fail=0

extract() { # extract <workflow> <step name> > script
  python3 -c '
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
for job in d["jobs"].values():
    for s in job.get("steps", []):
        if s.get("name") == sys.argv[2]:
            print(s["run"]); sys.exit(0)
sys.exit("step not found: " + sys.argv[2])' "$1" "$2"
}
extract "$WF_DIR/tf-changed-stacks.yml" "Select the stacks" >"$work/select.sh" || { echo "❌ FAIL  cannot extract the selector"; exit 1; }
extract "$WF_DIR/tf-stacks-gate.yml" "every job succeeded (a skip only when nothing was selected)" >"$work/gate.sh" || { echo "❌ FAIL  cannot extract the gate"; exit 1; }
default_of() { python3 -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1]))[True]["workflow_call"]["inputs"][sys.argv[2]]["default"])' "$WF_DIR/tf-changed-stacks.yml" "$1"; }
DEFAULT_RUN_ALL="$(default_of run_all_globs)"
DEFAULT_IGNORE="$(default_of ignore_globs)"

# ── the fixture repo ──────────────────────────────────────────────────────────
R="$work/repo"; mkdir -p "$R" && cd "$R" || exit 1
git init -q -b main && git config user.email t@t && git config user.name t
mk() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" >"$1"; }
for e in tst prd; do
  mk "terraform/$e/net/main.tf" 'resource "null_resource" "n" {}'
  mk "terraform/$e/app/main.tf" 'module "svc" {
  source = "../../../modules/svc"
}
module "remote" {
  source = "git::https://github.com/sbe-devops/tf-aws-ecr.git?ref=v0.10.0"
}'
  mk "terraform/$e/app/.terraform.lock.hcl" '# lock'
done
mk modules/svc/main.tf 'module "base" {
  source = "../base"
}'
mk modules/base/main.tf 'variable "x" {}'
# PROOF's probes on #16: a file() target, a symlink target, a module that gets deleted.
mk terraform/tst/net/policy.tf 'locals {
  policy = file("${path.module}/../../../shared/policy.json")
}'
mk shared/policy.json '{}'
mk shared/providers.tf 'provider "null" {}'
ln -s ../../../shared/providers.tf terraform/prd/net/providers.tf
mk terraform/prd/net/old.tf 'module "old" {
  source = "../../../modules/old"
}'
mk modules/old/main.tf 'variable "y" {}'
mk scripts/helper.sh 'echo'
mk docs/README.md 'docs'
mk .github/workflows/terraform.yml 'on: push'
git add -A && git commit -q -m base
BASE="$(git rev-parse HEAD)"

# change <files...>: a commit on top of BASE (on a fresh branch) that touches each file; prints its sha
change() {
  git checkout -q -B "c$RANDOM" "$BASE"
  for f in "$@"; do mkdir -p "$(dirname "$f")"; echo "# $RANDOM" >>"$f"; done
  git add -A && git commit -q -m change --allow-empty && git rev-parse HEAD
}

# sel <event> <base> <head> [stack_globs] → runs the selector; sets SEL_OUT (GITHUB_OUTPUT) and SEL_RC
sel() {
  : >"$work/gho"; : >"$work/sum"
  EVENT_NAME="$1" PR_BASE="$2" PR_HEAD="$3" PUSH_BEFORE="$2" PUSH_AFTER="$3" \
    STACK_GLOBS="${4:-terraform/*/*}" RUN_ALL_GLOBS="${RUN_ALL:-$DEFAULT_RUN_ALL}" IGNORE_GLOBS="${IGNORE-$DEFAULT_IGNORE}" \
    GITHUB_OUTPUT="$work/gho" GITHUB_STEP_SUMMARY="$work/sum" bash "$work/select.sh" >"$work/log" 2>&1
  SEL_RC=$?
  SEL_OUT="$(cat "$work/gho")"
}
val() { sed -n "s/^$1=//p" <<<"$SEL_OUT"; }
expect() { # expect <label> <want count> <want stacks json> <want all>
  if [[ $SEL_RC -eq 0 && "$(val count)" == "$2" && "$(val stacks)" == "$3" && "$(val all)" == "$4" ]]; then
    printf '✅ %s\n' "$1"; pass=$((pass + 1))
  else
    printf '❌ FAIL  %s\n        want count=%s stacks=%s all=%s; got rc=%s %s\n' "$1" "$2" "$3" "$4" "$SEL_RC" "$(tr '\n' ' ' <<<"$SEL_OUT")"
    sed 's/^/        > /' "$work/log" | tail -4; fail=$((fail + 1))
  fi
}
ALL='["terraform/prd/app","terraform/prd/net","terraform/tst/app","terraform/tst/net"]'
# delete <paths...>: a commit on top of BASE that removes them; prints its sha
delete() {
  git checkout -q -B "d$RANDOM" "$BASE"; git rm -rq "$@" && git commit -q -m delete && git rev-parse HEAD
}

h="$(change modules/svc/main.tf)";          sel pull_request "$BASE" "$h"; expect "a changed module selects ONLY its consumers (both app stacks)" 2 '["terraform/prd/app","terraform/tst/app"]' false
h="$(change modules/base/main.tf)";         sel pull_request "$BASE" "$h"; expect "a module of a module selects its consumers TRANSITIVELY" 2 '["terraform/prd/app","terraform/tst/app"]' false
h="$(change terraform/prd/net/main.tf)";    sel pull_request "$BASE" "$h"; expect "a stack's own file selects only that stack" 1 '["terraform/prd/net"]' false
h="$(change terraform/tst/net/variables.tf)"; sel push "$BASE" "$h";      expect "a push selects from before..after the same way (a new file in the stack)" 1 '["terraform/tst/net"]' false
h="$(change docs/README.md)";               sel pull_request "$BASE" "$h"; expect "a change to only ignored files (Markdown) selects NONE" 0 '[]' false
h="$(change shared/policy.json)";           sel pull_request "$BASE" "$h"; expect "a file() target selects the stack that reads it (PROOF probe 1)" 1 '["terraform/tst/net"]' false
h="$(change shared/providers.tf)";          sel pull_request "$BASE" "$h"; expect "a symlink target selects the stack that links it (PROOF probe 2)" 1 '["terraform/prd/net"]' false
h="$(delete modules/old)";                  sel pull_request "$BASE" "$h"; expect "a DELETED module selects its consumer (PROOF probe 3)" 1 '["terraform/prd/net"]' false
h="$(change scripts/helper.sh)";            sel pull_request "$BASE" "$h"; expect "a changed file in NO closure and not ignored selects ALL (the fail-safe)" 4 "$ALL" true
if grep -q "belongs to no stack and isn't ignored: scripts/helper.sh" "$work/log"; then printf '✅ %s\n' "...and says which file"; pass=$((pass+1)); else printf '❌ FAIL  %s\n' "...and says which file"; fail=$((fail+1)); fi
h="$(change modules/svc/main.tf)";          sel pull_request "$BASE" "$h"
if [[ "$(val matrix)" == '{"include":[{"stack":"terraform/prd/app","paths":"modules/base\nmodules/svc\nterraform/prd/app"},{"stack":"terraform/tst/app","paths":"modules/base\nmodules/svc\nterraform/tst/app"}]}' ]]; then printf '✅ %s\n' "the matrix carries each stack's closure as paths (for tf-apply's superseded check)"; pass=$((pass+1)); else printf '❌ FAIL  %s\n        got %s\n' "the matrix carries each stack's closure as paths (for tf-apply's superseded check)" "$(val matrix)"; fail=$((fail+1)); fi
h="$(change .github/workflows/terraform.yml)"; sel pull_request "$BASE" "$h"; expect "a workflow change selects ALL" 4 "$ALL" true
h="$(change .github/actions/setup/action.yml)"; sel pull_request "$BASE" "$h"; expect "a composite-action change selects ALL (not swallowed by the .github/** ignore)" 4 "$ALL" true
h="$(change .github/CODEOWNERS)";           sel pull_request "$BASE" "$h"; expect "other .github/ files (CODEOWNERS) are ignored" 0 '[]' false
h="$(change terraform/tst/app/.terraform.lock.hcl)"; sel pull_request "$BASE" "$h"; expect "a lockfile change selects ALL" 4 "$ALL" true
h="$(change)";                              sel pull_request "$BASE" "$h"; expect "an EMPTY diff selects ALL" 4 "$ALL" true
h="$(change terraform/prd/net/main.tf)";    sel push 0000000000000000000000000000000000000000 "$h"; expect "a push with no before (a new branch) selects ALL" 4 "$ALL" true
# ...by its OWN rule (no diff base), not by the accident of `git diff 0000…` failing:
if grep -q "ALL: no diff base for event push" "$work/log"; then printf '✅ %s\n' "a push with no before is ALL because there is no diff base"; pass=$((pass+1)); else printf '❌ FAIL  %s\n' "a push with no before is ALL because there is no diff base"; sed 's/^/        > /' "$work/log" | head -2; fail=$((fail+1)); fi
sel workflow_dispatch "" "";                                               expect "workflow_dispatch (no diff) selects ALL" 4 "$ALL" true
sel pull_request "$BASE" deadbeefdeadbeefdeadbeefdeadbeefdeadbeef;         expect "a diff that can't be computed selects ALL" 4 "$ALL" true
h="$(change terraform/prd/net/main.tf docs/README.md modules/svc/main.tf)"; sel pull_request "$BASE" "$h"; expect "a mixed change selects the union (the Markdown ignored)" 3 '["terraform/prd/app","terraform/prd/net","terraform/tst/app"]' false
# A PR is diffed from its merge base: a later commit on main is not the PR's change.
h="$(change terraform/prd/net/main.tf)"; git checkout -q -B main2 "$BASE"; echo '# main moved' >>modules/svc/main.tf; git commit -qam main-moves; m="$(git rev-parse HEAD)"
sel pull_request "$m" "$h"; expect "a PR is diffed from the merge base (main's own later change is not selected)" 1 '["terraform/prd/net"]' false
# `*` stays inside one segment: under these globs only the two net dirs are STACKS (an app change, outside
# every closure, then selects ALL of them: the fail-safe). A `*` that crossed `/` would make every terraform dir
# a stack through `terraform/*`, and ALL would be four.
h="$(change terraform/prd/app/main.tf)"; sel pull_request "$BASE" "$h" $'terraform/*\nterraform/*/net'; expect "\`*\` stays within one path segment" 2 '["terraform/prd/net","terraform/tst/net"]' true
# no stack at all, and a module escaping the repo: the selector stops.
h="$(change terraform/prd/net/main.tf)"; sel pull_request "$BASE" "$h" 'nowhere/*'
if [[ $SEL_RC -ne 0 ]] && grep -q "holds a \*.tf file" "$work/log"; then printf '✅ %s\n' "no stack matches the globs: refused"; pass=$((pass+1)); else printf '❌ FAIL  %s (rc=%s)\n' "no stack matches the globs: refused" "$SEL_RC"; fail=$((fail+1)); fi
git checkout -q -B esc "$BASE"; mk terraform/prd/net/escape.tf 'module "x" {
  source = "../../../../outside"
}'; git add -A; git commit -qm esc; h="$(git rev-parse HEAD)"; sel pull_request "$BASE" "$h"
if [[ $SEL_RC -ne 0 ]] && grep -q "leaves the repository" "$work/log"; then printf '✅ %s\n' "a module source leaving the repo: refused"; pass=$((pass+1)); else printf '❌ FAIL  %s (rc=%s)\n' "a module source leaving the repo: refused" "$SEL_RC"; fail=$((fail+1)); fi

# ── the gate ──────────────────────────────────────────────────────────────────
gate() { # gate <label> <want 0|1> <results json> <selected> [may_skip]
  RESULTS="$3" SELECTED="$4" MAY_SKIP="${5:-plan}" NOT_THIS_EVENT="${NTE:-}" CHANGES_JOB=changes bash "$work/gate.sh" >"$work/glog" 2>&1; rc=$?
  if [[ $rc -eq $2 ]]; then printf '✅ gate: %s\n' "$1"; pass=$((pass + 1)); else printf '❌ FAIL  gate: %s (rc=%s, want %s)\n' "$1" "$rc" "$2"; sed 's/^/        > /' "$work/glog" | tail -2; fail=$((fail + 1)); fi
}
gate "changes + plan succeeded: open"                          0 '{"changes":{"result":"success"},"plan":{"result":"success"}}' 2
gate "plan skipped and NOTHING selected: open"                  0 '{"changes":{"result":"success"},"plan":{"result":"skipped"}}' 0
gate "plan SKIPPED with stacks selected: closed"                1 '{"changes":{"result":"success"},"plan":{"result":"skipped"}}' 2
gate "plan skipped and the count is missing: closed"            1 '{"changes":{"result":"success"},"plan":{"result":"skipped"}}' ""
gate "changes skipped (only plan may skip): closed"             1 '{"changes":{"result":"skipped"},"plan":{"result":"skipped"}}' 0
gate "a failed plan: closed"                                    1 '{"changes":{"result":"success"},"plan":{"result":"failure"}}' 2
gate "a cancelled plan: closed"                                 1 '{"changes":{"result":"success"},"plan":{"result":"cancelled"}}' 2
gate "the changes job failed: closed"                           1 '{"changes":{"result":"failure"},"plan":{"result":"skipped"}}' ""
gate "an empty needs gates nothing: closed"                     1 '{}' 0
gate "plan MISSING from needs (never checked): closed (PROOF 4)" 1 '{"changes":{"result":"success"}}' 3
gate "changes MISSING from needs: closed"                       1 '{"plan":{"result":"success"}}' 1
# not_this_event: the README's one-workflow shape (plan on PRs, apply on pushes), on both events (PROOF 3).
NTE=apply gate "a PR: plan ran, apply skipped (not this event): open"     0 '{"changes":{"result":"success"},"plan":{"result":"success"},"apply":{"result":"skipped"}}' 3 $'plan\napply'
NTE=plan gate "a push: apply ran, plan skipped (not this event): open"    0 '{"changes":{"result":"success"},"plan":{"result":"skipped"},"apply":{"result":"success"}}' 3 $'plan\napply'
NTE=apply gate "a PR: PLAN skipped with stacks selected: still closed"    1 '{"changes":{"result":"success"},"plan":{"result":"skipped"},"apply":{"result":"skipped"}}' 3 $'plan\napply'
NTE=plan gate "a push: a FAILED apply: closed"                            1 '{"changes":{"result":"success"},"plan":{"result":"skipped"},"apply":{"result":"failure"}}' 3 $'plan\napply'
NTE=apply gate "a not_this_event job missing from needs: closed"          1 '{"changes":{"result":"success"},"plan":{"result":"success"}}' 3 plan
gate "results that aren't JSON: closed"                         1 'not json' 0

echo "changed-stacks: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
