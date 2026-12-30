#!/usr/bin/env bash
# pr-review-repo-skills-test.sh — Tests for skills/pr-review/scripts/repo-skills.sh
# (pr-review step 3g): repository review skills are listed and staged only from
# the base checkout's HEAD commit, never from the working tree or the PR head.
#
# Run from the repo root:
#   bash scripts/pr-review-repo-skills-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TOOL="${REPO_ROOT}/skills/pr-review/scripts/repo-skills.sh"
FAILURES=0

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

pass() { echo "PASS: $1"; }
fail() {
  echo "FAIL: $1"
  [[ $# -lt 3 ]] || { echo "  expected: $2"; echo "  actual:   $3"; }
  FAILURES=$((FAILURES + 1))
}
check() {
  if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1" "$2" "$3"; fi
}

WS="${TMP}/ws"
REPO="${WS}/target-repo"
mkdir -p "${REPO}"
git -C "${REPO}" init -q -b main
git -C "${REPO}" config user.email test@example.com
git -C "${REPO}" config user.name test

skill() {
  mkdir -p "${REPO}/$(dirname "$1")"
  printf '%s' "$2" > "${REPO}/$1"
}

skill .agents/skills/sql-review/SKILL.md $'---\nname: sql-review\ndescription: >-\n  Reviews SQL migrations\n  for reversibility.\n---\n\nBase rule.\n'
skill .agents/skills/sql-review/references/rules.md $'Base reference.\n'
skill .agents/skills/release-notes/SKILL.md $'---\nname: release-notes\ndescription: "Drafts release notes."\n---\nBody.\n'
# Description shapes beyond single-line and block scalars: the value starting on
# the next indented line, a plain scalar folded over several lines, and a
# double-quoted scalar wrapped over several lines.
skill .agents/skills/next-line/SKILL.md $'---\nname: next-line\ndescription:\n  Reviews API changes\n  for compatibility.\nlicense: MIT\n---\nBody.\n'
skill .agents/skills/folded-plain/SKILL.md $'---\nname: folded-plain\ndescription: Reviews cache\n  invalidation logic\n  in this repository.\n---\nBody.\n'
skill .agents/skills/quoted-wrapped/SKILL.md $'---\nname: quoted-wrapped\ndescription: "Reviews queue handlers\n  for retry safety."\n---\nBody.\n'
# A harness skill name (staged beside pr-review) is already loaded: skipped.
skill .agents/skills/code-review/SKILL.md $'---\nname: code-review\ndescription: Override.\n---\n'
# Invalid name, nested skill, and missing description: skipped.
skill .agents/skills/Bad_Name/SKILL.md $'---\ndescription: Bad name.\n---\n'
skill .agents/skills/group/nested/SKILL.md $'---\ndescription: Nested.\n---\n'
skill .agents/skills/nodesc/SKILL.md $'---\nname: nodesc\n---\nBody.\n'
# Same name in .claude/skills: .agents/skills wins.
skill .claude/skills/sql-review/SKILL.md $'---\ndescription: Claude copy.\n---\n'
ln -s ../.agents/skills/release-notes "${REPO}/.claude/skills/linked"
git -C "${REPO}" add -A
git -C "${REPO}" commit -qm base
REV="$(git -C "${REPO}" rev-parse HEAD)"

# PR-head stand-ins: an uncommitted edit to the relevant skill, a skill only in
# the working tree, and a PR-head copy under pr-head/. None may be read.
printf 'PR HEAD MARKER\n' >> "${REPO}/.agents/skills/sql-review/SKILL.md"
skill .agents/skills/head-only/SKILL.md $'---\ndescription: Added on the PR head.\n---\n'
mkdir -p "${WS}/pr-head/.agents/skills/pr-only"
printf -- $'---\ndescription: PR head.\n---\n' > "${WS}/pr-head/.agents/skills/pr-only/SKILL.md"

list_out="$(bash "${TOOL}" list --workspace "${WS}")"
check "list-rev" "${REV}" "$(jq -r '.rev' <<< "${list_out}")"
check "list-names" '["folded-plain","next-line","quoted-wrapped","release-notes","sql-review"]' \
  "$(jq -c '[.skills[].name]' <<< "${list_out}")"
check "list-next-line-description" "Reviews API changes for compatibility." \
  "$(jq -r '.skills[] | select(.name == "next-line") | .description' <<< "${list_out}")"
check "list-folded-plain-description" "Reviews cache invalidation logic in this repository." \
  "$(jq -r '.skills[] | select(.name == "folded-plain") | .description' <<< "${list_out}")"
check "list-wrapped-quoted-description" "Reviews queue handlers for retry safety." \
  "$(jq -r '.skills[] | select(.name == "quoted-wrapped") | .description' <<< "${list_out}")"
check "list-folded-description" "Reviews SQL migrations for reversibility." \
  "$(jq -r '.skills[] | select(.name == "sql-review") | .description' <<< "${list_out}")"
check "list-agents-dir-wins" ".agents/skills/sql-review/SKILL.md" \
  "$(jq -r '.skills[] | select(.name == "sql-review") | .path' <<< "${list_out}")"
check "list-quoted-description" "Drafts release notes." \
  "$(jq -r '.skills[] | select(.name == "release-notes") | .description' <<< "${list_out}")"

# Write a selection file: selection <file> <rev> <personas JSON object>.
selection() {
  jq -n --arg rev "$2" --argjson personas "$3" '{rev: $rev, personas: $personas}' > "$1"
}

selection "${TMP}/sel.json" "${REV}" '{"correctness": ["sql-review"]}'
staged="$(bash "${TOOL}" stage --workspace "${WS}" --selection "${TMP}/sel.json")"
check "stage-prints-path" "${WS}/repo-skills/correctness/sql-review/SKILL.md" "${staged}"
check "stage-base-content" "$(git -C "${REPO}" show "${REV}:.agents/skills/sql-review/SKILL.md")" \
  "$(cat "${WS}/repo-skills/correctness/sql-review/SKILL.md")"
if grep -q 'PR HEAD MARKER' "${WS}/repo-skills/correctness/sql-review/SKILL.md"; then
  fail "stage-ignores-working-tree-edit"
else
  pass "stage-ignores-working-tree-edit"
fi
check "stage-copies-references" "Base reference." \
  "$(cat "${WS}/repo-skills/correctness/sql-review/references/rules.md")"
check "stage-no-leftover-temp" "" "$(find "${WS}/repo-skills" -maxdepth 1 -name '.stage.*')"

expect_exit() {
  local name="$1" want="$2"
  shift 2
  local got=0
  bash "${TOOL}" "$@" >/dev/null 2>&1 || got=$?
  check "${name}" "${want}" "${got}"
}

stage_case() {
  local name="$1" want="$2" rev="$3" personas="$4"
  selection "${TMP}/${name}.json" "${rev}" "${personas}"
  expect_exit "${name}" "${want}" stage --workspace "${WS}" --selection "${TMP}/${name}.json"
}

other_rev="$(printf '%040d' 0)"
stage_case "stage-rejects-other-rev" 3 "${other_rev}" '{"security": ["sql-review"]}'
stage_case "stage-rejects-unknown-persona" 3 "${REV}" '{"nope": ["sql-review"]}'
stage_case "stage-rejects-harness-skill" 3 "${REV}" '{"security": ["code-review"]}'
stage_case "stage-rejects-head-only-skill" 3 "${REV}" '{"security": ["head-only"]}'
stage_case "stage-rejects-pr-head-skill" 3 "${REV}" '{"security": ["pr-only"]}'
# One bad entry fails the whole selection before anything is written.
stage_case "stage-rejects-partly-bad-selection" 3 "${REV}" '{"security": ["release-notes", "pr-only"]}'
stage_case "stage-rejects-empty-skill-list" 2 "${REV}" '{"security": []}'
expect_exit "stage-requires-selection" 2 stage --workspace "${WS}"
expect_exit "unknown-command" 2 nope
check "stage-failure-writes-nothing" "" "$(ls -A "${WS}/repo-skills/security" 2>/dev/null || true)"

selection "${TMP}/multi.json" "${REV}" '{"security": ["sql-review"], "docs-currency": ["release-notes"]}'
check "stage-multiple-personas" \
  "${WS}/repo-skills/security/sql-review/SKILL.md ${WS}/repo-skills/docs-currency/release-notes/SKILL.md" \
  "$(bash "${TOOL}" stage --workspace "${WS}" --selection "${TMP}/multi.json" | tr '\n' ' ' | sed 's/ $//')"

# A persona that is not a dimension never applies skills.
stage_case "stage-rejects-non-dimension-persona" 3 "${REV}" '{"challenger": ["sql-review"]}'

# The role is read as a YAML scalar: quotes and an inline comment are accepted
# (the persona loader and composer accept them); other values are not. Run a
# copy of the skill so custom personas can be added beside the real ones.
COPY_ROOT="${TMP}/copy/skills"
mkdir -p "${COPY_ROOT}"
cp -R "${REPO_ROOT}/skills/pr-review" "${COPY_ROOT}/pr-review"
COPY_TOOL="${COPY_ROOT}/pr-review/scripts/repo-skills.sh"
persona() {
  printf -- '---\nname: %s\n%s\n---\nBody.\n' "$1" "$2" > "${COPY_ROOT}/pr-review/sub-agents/$1.md"
}
persona role-quoted 'role: "dimension"'
persona role-single-quoted "role: 'dimension'"
persona role-comment 'role: dimension # review pass'
persona role-quoted-comment 'role: "dimension"   # review pass'
persona role-trailing-space 'role: dimension   '
persona role-other 'role: "synthesis"'
persona role-quote-mismatch 'role: "dimension'
persona role-in-comment 'role: # dimension'
persona role-suffix 'role: dimension-extra'
for p in role-quoted role-single-quoted role-comment role-quoted-comment role-trailing-space; do
  selection "${TMP}/${p}.json" "${REV}" "$(jq -nc --arg p "${p}" '{($p): ["sql-review"]}')"
  got=0
  bash "${COPY_TOOL}" stage --workspace "${TMP}/copyws" --repo "${REPO}" --selection "${TMP}/${p}.json" >/dev/null 2>&1 || got=$?
  check "stage-accepts-${p}" 0 "${got}"
done
for p in role-other role-quote-mismatch role-in-comment role-suffix; do
  selection "${TMP}/${p}.json" "${REV}" "$(jq -nc --arg p "${p}" '{($p): ["sql-review"]}')"
  got=0
  bash "${COPY_TOOL}" stage --workspace "${TMP}/copyws" --repo "${REPO}" --selection "${TMP}/${p}.json" >/dev/null 2>&1 || got=$?
  check "stage-rejects-${p}" 3 "${got}"
done

# A duplicate selection is staged once; a failure leaves nothing behind.
rm -rf "${WS}/repo-skills"
stage_case "stage-dedupes-selection" 0 "${REV}" '{"correctness": ["sql-review", "sql-review"]}'
check "stage-dedupes-selection-output" "sql-review" "$(ls "${WS}/repo-skills/correctness")"
rm -rf "${WS}/repo-skills"
stage_case "stage-failure-is-atomic" 3 "${REV}" '{"correctness": ["sql-review"], "challenger": ["sql-review"]}'
check "stage-failure-is-atomic-output" "" "$(ls -A "${WS}/repo-skills" 2>/dev/null || true)"

# --base-branch: the checkout must be on the PR's target branch.
expect_exit "list-base-branch-match" 0 list --workspace "${WS}" --base-branch main
expect_exit "list-base-branch-mismatch" 4 list --workspace "${WS}" --base-branch release-1.x
expect_exit "stage-base-branch-mismatch" 4 stage --workspace "${WS}" --base-branch release-1.x --selection "${TMP}/sel.json"

# --repo points at a checkout whatever its directory name.
RENAMED="${TMP}/renamed-checkout"
cp -R "${REPO}" "${RENAMED}"
check "list-explicit-repo" "${REV}" "$(bash "${TOOL}" list --repo "${RENAMED}" --workspace "${TMP}/none" | jq -r '.rev')"

# A very large SKILL.md (SIGPIPE under pipefail) and a non-ASCII filename in a
# staged skill both work.
BIG="${TMP}/big/target-repo"
mkdir -p "${BIG}"
git -C "${BIG}" init -q -b main
mkdir -p "${BIG}/.agents/skills/huge" "${BIG}/.agents/skills/accent/references"
{ printf -- '---\ndescription: Reviews huge things.\n---\n'; head -c 400000 /dev/zero | tr '\0' 'x'; printf '\n'; } > "${BIG}/.agents/skills/huge/SKILL.md"
printf -- $'---\ndescription: Reviews accents.\n---\n' > "${BIG}/.agents/skills/accent/SKILL.md"
printf 'x\n' > "${BIG}/.agents/skills/accent/references/caf"$'\xc3\xa9'".md"
git -C "${BIG}" add -A
git -C "${BIG}" -c user.email=test@example.com -c user.name=test commit -qm base
BIG_REV="$(git -C "${BIG}" rev-parse HEAD)"
check "list-large-skill-md" '["accent","huge"]' \
  "$(bash "${TOOL}" list --repo "${BIG}" | jq -c '[.skills[].name] | sort')"
selection "${TMP}/big.json" "${BIG_REV}" '{"correctness": ["accent"]}'
bash "${TOOL}" stage --repo "${BIG}" --workspace "${TMP}/bigws" --selection "${TMP}/big.json" >/dev/null
check "stage-non-ascii-filename" "x" "$(cat "${TMP}/bigws/repo-skills/correctness/accent/references/caf"$'\xc3\xa9'".md")"

# No repository skills: an empty list.
EMPTY="${TMP}/empty/target-repo"
mkdir -p "${EMPTY}"
git -C "${EMPTY}" init -q -b main
printf 'readme\n' > "${EMPTY}/README.md"
git -C "${EMPTY}" add README.md
git -C "${EMPTY}" -c user.email=test@example.com -c user.name=test commit -qm base
check "list-empty" "[]" "$(bash "${TOOL}" list --repo "${EMPTY}" | jq -c '.skills')"

echo
if [[ "${FAILURES}" -gt 0 ]]; then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All pr-review repo-skills tests passed"
