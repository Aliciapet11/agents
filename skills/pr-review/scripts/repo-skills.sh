#!/usr/bin/env bash
# repo-skills.sh — Discover and stage repository review skills for pr-review
# step 3g from the trusted base checkout, never from the PR head.
#
# Invocation contract (authoritative):
#   repo-skills.sh list  [--repo <dir>] [--workspace <dir>]
#   repo-skills.sh stage [--repo <dir>] [--workspace <dir>] --selection <file>
#
#   --repo       Base checkout (default: <workspace>/target-repo).
#   --workspace  Default COMPOSE_STAGING_ROOT, else /sandbox/workspace.
#
#   list   Prints one JSON object on stdout:
#            {"rev": "<sha>", "skills": [{"name", "path", "description"}]}
#          `rev` is the commit the base checkout has at HEAD. A skill is a
#          regular file `.agents/skills/<name>/SKILL.md` or
#          `.claude/skills/<name>/SKILL.md` in that commit's tree (the working
#          tree and the PR head are never read). <name> must match
#          ^[a-z0-9][a-z0-9-]{0,63}$; a name in both directories is listed
#          once, from .agents/skills. Skipped: names of skills staged beside
#          this skill (the harness skills, already loaded), symlinks, nested
#          skills, and SKILL.md files with no frontmatter `description`.
#          `description` is the frontmatter value, folded to one line and cut
#          to 1024 characters. Only the frontmatter is read.
#   stage  Reads the selection file the caller wrote:
#            {"rev": "<sha>", "personas": {"<persona>": ["<skill>", ...]}}
#          and copies every regular file under each skill's directory, as
#          committed at `rev`, into <workspace>/repo-skills/<persona>/<skill>/.
#          `rev` must be the commit `list` reported (the base checkout's HEAD);
#          any other revision fails. Each <persona> must have a staged
#          sub-agents/<persona>.md, and each skill must be one `list` reports.
#          The whole selection is validated before anything is written.
#          Prints the staged SKILL.md paths, one per line.
#
#   Runtime invocation:
#     bash "${CLAUDE_CONFIG_DIR}/skills/pr-review/scripts/repo-skills.sh" list
#   On Pi replace CLAUDE_CONFIG_DIR with PI_CODING_AGENT_DIR; on Codex with
#   CODEX_HOME. The script resolves its siblings from its own location.
#
# Exit codes: 0 success; 2 usage or environment error (missing git or jq,
# no base checkout, unreadable selection); 3 invalid selection (wrong
# revision, unknown skill or persona). On failure stage writes nothing under
# repo-skills/.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SKILLS_ROOT="$(cd "${SKILL_DIR}/.." && pwd)"
NAME_RE='^[a-z0-9][a-z0-9-]{0,63}$'

_die() {
  local code="$1"
  shift
  printf 'repo-skills: %s\n' "$*" | tr -d '\r' >&2
  exit "${code}"
}

# Folded frontmatter description from a SKILL.md on stdin; empty when absent.
_description() {
  awk '
    NR == 1 { if ($0 !~ /^---[[:space:]]*$/) exit; next }
    /^---[[:space:]]*$/ { exit }
    in_desc {
      if ($0 ~ /^[[:space:]]+[^[:space:]]/ || $0 ~ /^[[:space:]]*$/) {
        line = $0; sub(/^[[:space:]]+/, "", line); sub(/[[:space:]]+$/, "", line)
        if (line != "") desc = (desc == "" ? line : desc " " line)
        next
      }
      in_desc = 0
    }
    /^description:/ {
      value = $0; sub(/^description:[[:space:]]*/, "", value); sub(/[[:space:]]+$/, "", value)
      # Any value may continue on following indented lines: a block scalar,
      # a plain or quoted scalar wrapped over several lines, or a value that
      # starts on the next line.
      in_desc = 1
      if (value ~ /^[>|][-+]?$/) value = ""
      else if (value ~ /^["'\'']/) quote = substr(value, 1, 1)
      desc = value
    }
    END {
      if (quote != "" && length(desc) >= 2 && substr(desc, length(desc), 1) == quote) {
        desc = substr(desc, 2, length(desc) - 2)
      }
      printf "%s", desc
    }
  '
}

_resolve_repo() {
  command -v git >/dev/null 2>&1 || _die 2 "git not found"
  command -v jq >/dev/null 2>&1 || _die 2 "jq not found"
  test -n "${REPO}" || REPO="${WORKSPACE}/target-repo"
  git -C "${REPO}" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || _die 2 "no base checkout at ${REPO}"
  REV="$(git -C "${REPO}" rev-parse --verify --quiet 'HEAD^{commit}')" \
    || _die 2 "base checkout has no HEAD commit"
}

# "<name><TAB><path>" for every candidate skill at REV, first directory wins.
_candidates() {
  git -C "${REPO}" ls-tree -r --full-tree "${REV}" -- .agents/skills .claude/skills \
    | while IFS=$'\t' read -r meta path; do
        case "${meta}" in 100644\ blob\ * | 100755\ blob\ *) ;; *) continue ;; esac
        case "${path}" in
          .agents/skills/*/SKILL.md | .claude/skills/*/SKILL.md) ;;
          *) continue ;;
        esac
        local name="${path#*/skills/}"
        name="${name%/SKILL.md}"
        [[ "${name}" =~ ${NAME_RE} ]] || continue
        test ! -f "${SKILLS_ROOT}/${name}/SKILL.md" || continue
        printf '%s\t%s\n' "${name}" "${path}"
      done \
    | awk -F '\t' '!seen[$1]++'
}

_list() {
  _resolve_repo
  local name path desc entries='[]'
  while IFS=$'\t' read -r name path; do
    desc="$(git -C "${REPO}" show "${REV}:${path}" | _description)"
    test -n "${desc}" || continue
    entries="$(jq -c --arg n "${name}" --arg p "${path}" --arg d "${desc:0:1024}" \
      '. + [{name: $n, path: $p, description: $d}]' <<<"${entries}")"
  done < <(_candidates)
  jq -n --arg rev "${REV}" --argjson skills "${entries}" '{rev: $rev, skills: $skills}'
}

_stage() {
  _resolve_repo
  test -n "${SELECTION}" || _die 2 "--selection is required"
  if test ! -f "${SELECTION}" || test ! -r "${SELECTION}"; then
    _die 2 "selection not readable: ${SELECTION}"
  fi
  jq -e '(.rev | type == "string")
    and (.personas | type == "object")
    and ([.personas[] | (type == "array" and length > 0 and all(.[]; type == "string"))] | all)' \
    "${SELECTION}" >/dev/null 2>&1 \
    || _die 2 "selection must be {\"rev\": string, \"personas\": {persona: [skill, ...]}}"
  local want_rev
  want_rev="$(jq -r '.rev' "${SELECTION}")"
  test "${want_rev}" = "${REV}" \
    || _die 3 "selection rev is not the base checkout's HEAD (${REV}); repository skills load only from it"

  local candidates pairs persona name path
  candidates="$(_candidates)"
  pairs="$(jq -r '.personas | to_entries[] | .key as $p | .value[] | [$p, .] | @tsv' "${SELECTION}")"
  test -n "${pairs}" || _die 2 "selection names no skills"
  local entries=()
  while IFS=$'\t' read -r persona name; do
    if ! [[ "${persona}" =~ ${NAME_RE} ]] || test ! -f "${SKILL_DIR}/sub-agents/${persona}.md"; then
      _die 3 "unknown persona: ${persona}"
    fi
    path="$(awk -F '\t' -v n="${name}" '$1 == n { print $2 }' <<<"${candidates}")"
    test -n "${path}" || _die 3 "not a repository skill at ${REV}: ${name}"
    entries+=("${persona}"$'\t'"${name}"$'\t'"${path%/SKILL.md}")
  done <<<"${pairs}"

  mkdir -p "${WORKSPACE}/repo-skills"
  STAGE_TMP="$(mktemp -d "${WORKSPACE}/repo-skills/.stage.XXXXXX")"
  trap 'rm -rf "${STAGE_TMP}"' EXIT
  local entry rest dir meta file rel
  for entry in "${entries[@]}"; do
    persona="${entry%%$'\t'*}"
    rest="${entry#*$'\t'}"
    name="${rest%%$'\t'*}"
    dir="${rest#*$'\t'}"
    mkdir -p "${STAGE_TMP}/${persona}/${name}"
    while IFS=$'\t' read -r meta file; do
      case "${meta}" in 100644\ blob\ * | 100755\ blob\ *) ;; *) continue ;; esac
      rel="${file#"${dir}"/}"
      mkdir -p "${STAGE_TMP}/${persona}/${name}/$(dirname "${rel}")"
      git -C "${REPO}" show "${REV}:${file}" >"${STAGE_TMP}/${persona}/${name}/${rel}"
    done < <(git -C "${REPO}" ls-tree -r --full-tree "${REV}" -- "${dir}/")
  done
  for entry in "${entries[@]}"; do
    persona="${entry%%$'\t'*}"
    rest="${entry#*$'\t'}"
    name="${rest%%$'\t'*}"
    mkdir -p "${WORKSPACE}/repo-skills/${persona}"
    rm -rf "${WORKSPACE:?}/repo-skills/${persona}/${name}"
    mv "${STAGE_TMP}/${persona}/${name}" "${WORKSPACE}/repo-skills/${persona}/${name}"
    printf '%s\n' "${WORKSPACE}/repo-skills/${persona}/${name}/SKILL.md"
  done
}

CMD="${1:-}"
test "$#" -eq 0 || shift
REPO=""
WORKSPACE="${COMPOSE_STAGING_ROOT:-/sandbox/workspace}"
SELECTION=""
while test "$#" -gt 0; do
  case "$1" in
    --repo | --workspace | --selection)
      test "$#" -ge 2 || _die 2 "$1 needs a value"
      case "$1" in
        --repo) REPO="$2" ;;
        --workspace) WORKSPACE="$2" ;;
        --selection) SELECTION="$2" ;;
      esac
      shift 2
      ;;
    *) _die 2 "unknown argument: $1" ;;
  esac
done

case "${CMD}" in
  list) _list ;;
  stage) _stage ;;
  *) _die 2 "usage: repo-skills.sh list|stage [flags]" ;;
esac
