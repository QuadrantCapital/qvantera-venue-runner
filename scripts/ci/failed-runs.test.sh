#!/usr/bin/env bash
# A copy of qvantera-core's scripts/core/failed-runs.test.sh: change it there first.
# scripts/ci/failed-runs.sh against a `gh` shim holding a repository's runs, jobs and issues, and the lines of
# failed-runs.yml that decide what is told and with which rights. No network. Each case is proven able to fail: a
# mutation of a copy must make the cases fail.
# shellcheck disable=SC2016 # jq's variables, Actions' expressions and Markdown's backticks
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
mkdir -p "${work}/bin"
# RUNS, JOBS, ISSUES, COMMENTS: what GitHub has. BEHIND: a run the list still shows in progress. DOWN: the calls
# whose arguments hold it fail. Issues come in two pages, and without --paginate only the first.
cat >"${work}/bin/gh" <<'SHIM'
#!/usr/bin/env bash
set -euo pipefail
[ -z "${DOWN:-}" ] || [[ "$*" != *"${DOWN}"* ]] || { echo "HTTP 502" >&2; exit 1; }
if [ "$1" = issue ]; then
  { printf '%s|' "$@" | tr '\n' ' '; echo; } >>"${FAKE_DIR}/writes"
  exit 0
fi
pages=1
[ "$2" != --paginate ] || { pages=2; set -- "$1" "${@:3}"; }
filter=.
[ "${3:-}" != --jq ] || filter="$4"
path="${2#repos/Org/core/}"
case "${path}" in
  actions/workflows/*/runs\?branch=*\&per_page=100)
    file="${path#actions/workflows/}" branch="${path#*branch=}"
    jq -n --argjson runs "[${RUNS}]" --arg path ".github/workflows/${file%%/*}" --arg branch "${branch%%&*}" --arg behind "${BEHIND:-}" '{workflow_runs:
      [$runs[] | select(.path == $path and .head_branch == $branch) | if "\(.id)" == $behind then . + {status: "in_progress", conclusion: null} else . end]}' ;;
  actions/runs/*/jobs\?per_page=100)
    id="${path#actions/runs/}"
    jq -n --argjson jobs "{${JOBS:-}}" --arg id "${id%%/*}" '{jobs: ($jobs[$id] // [])}' ;;
  actions/runs/*) jq -n --argjson runs "[${RUNS}]" --arg id "${path##*/}" '$runs[] | select("\(.id)" == $id)' ;;
  issues\?state=open\&per_page=100) jq -n --argjson issues "[${ISSUES:-}]" --argjson pages "${pages}" '$issues[0:1], (select($pages == 2) | $issues[1:])' ;;
  issues/7/comments\?per_page=100) jq -n --argjson comments "[${COMMENTS:-}]" '$comments' ;;
  *) echo "gh shim: unexpected gh $*" >&2; exit 99 ;;
esac | jq -r "${filter}"
SHIM
chmod +x "${work}/bin/gh"
export PATH="${work}/bin:${PATH}" FAKE_DIR="${work}" GITHUB_REPOSITORY=Org/core ASSIGNEE=owner
export RUNS JOBS ISSUES COMMENTS

failed=0
# check <case> <got> <want>. Under a mutation (QUIET) the first case that fails is named, and ends it.
check() {
  if [ "$2" = "$3" ]; then
    [ -n "${QUIET:-}" ] || echo "ok: $1"
  elif [ -n "${QUIET:-}" ]; then
    echo "$1"
    exit 1
  else
    printf '::error::failed-runs test: %s\n  want %s\n  got  %s\n' "$1" "$3" "$2" >&2
    failed=$((failed + 1))
  fi
}
# run <id> <conclusion, or - while it runs> [event] [attempt] [branch] [workflow]
run() {
  local state="\"completed\",\"conclusion\":\"$2\""
  [ "$2" != - ] || state='"in_progress","conclusion":null'
  printf '{"id":%s,"run_number":%s,"run_attempt":%s,"event":"%s","head_branch":"%s","path":".github/workflows/%s.yml","head_sha":"sha%s","html_url":"https://run/%s","status":%s}' \
    "$1" "$1" "${4:-1}" "${3:-push}" "${5:-dev}" "${6:-core}" "$1" "$1" "${state}"
}
# jobs <run> <name,conclusion,minute it ended[,failed step]>…
jobs() {
  local id="$1"
  shift
  jq -cn --arg id "${id}" '{($id): [$ARGS.positional[] | split(",") | {name: .[0], conclusion: .[1], completed_at: "2026-01-01T00:0\(.[2]):00Z", steps: [{name: "Set up job", conclusion: "success"}, (select(.[3]) | {name: .[3], conclusion: "failure"})]}]}' --args "$@" | sed 's/^{//; s/}$//'
}
issue() { printf '{"number":%s,"title":"%s","user":{"login":"%s"},"body":"%s"}' "$1" "$2" "$3" "${4:-}"; }
# told <script> <the run that ended>: what it wrote, after `failed` when it failed
told() {
  : >"${work}/writes"
  RUN_ID="$2" bash "$1" >/dev/null 2>&1 || echo failed
  cat "${work}/writes"
}
nothing=''
bot='github-actions[bot]'
e2e='First failed: job `e2e-dev`, step `The stack` (failure).'
rest='The next green run closes this issue. Until then a comment here is another failure, not a repeat of this one.'
created() { echo "issue|create|--repo|Org/core|--title|$1|--assignee|owner|--body|$2  ${rest}|"; }
closed() { echo "issue|close|7|--repo|Org/core|--comment|Green again at sha$1: https://run/$1|"; }

cases() {
  local s="$1" workflow="$2" file why='(cancelled: it ran out of time, waited a day for a runner, or was stopped by hand).'
  failed=0
  ISSUES='' COMMENTS=''
  JOBS="$(jobs 2 plan,success,1 tested,cancelled,2 e2e-dev,failure,3,'The stack' mirror,failure,4,'Copy' packages,skipped,1)"
  RUNS="$(run 2 failure),$(run 1 success)"
  check "a red run opens an issue for the owner, by the first job that failed" "$(told "${s}" 2)" "$(created 'core.yml is red on dev' "${e2e} Commit sha2, https://run/2")"
  RUNS="$(run 2 failure schedule 1 main eol)"
  check "a schedule's too, under its workflow and branch" "$(told "${s}" 2)" "$(created 'eol.yml is red on main' "${e2e} Commit sha2, https://run/2")"
  RUNS="$(run 2 failure),$(run 1 success)"
  check "though the list is behind" "$(BEHIND=2 told "${s}" 2)" "$(created 'core.yml is red on dev' "${e2e} Commit sha2, https://run/2")"
  RUNS="$(run 3 -),$(run 2 failure)"
  check "and a newer run has started" "$(told "${s}" 2)" "$(created 'core.yml is red on dev' "${e2e} Commit sha2, https://run/2")"
  RUNS="$(run 2 startup_failure)" JOBS=''
  check "a run GitHub did not start is red" "$(told "${s}" 2)" "$(created 'core.yml is red on dev' "First failed: no job started (startup_failure). Commit sha2, https://run/2")"
  RUNS="$(run 2 failure)" JOBS="$(jobs 2 '$(echo run)`echo run`,failure,1')"
  check "a name is text" "$(told "${s}" 2)" "$(created 'core.yml is red on dev' 'First failed: job `$(echo run)`echo run`` (failure). Commit sha2, https://run/2')"

  RUNS="$(run 2 cancelled),$(run 1 success)" JOBS="$(jobs 2 plan,success,0 packages,skipped,0 audit,cancelled,1)"
  check "a cancelled run that had a job is red" "$(told "${s}" 2)" "$(created 'core.yml is red on dev' "First failed: job \`audit\` ${why} Commit sha2, https://run/2")"
  JOBS=''
  check "one that had none was replaced, and the one before it stands" "$(told "${s}" 2)" "${nothing}"
  RUNS="$(run 3 cancelled),$(run 2 failure)" JOBS="$(jobs 2 e2e-dev,failure,3,'The stack')"
  check "green or red" "$(told "${s}" 3)" "$(created 'core.yml is red on dev' "${e2e} Commit sha2, https://run/2")"

  ISSUES="$(issue 5 'core.yml is red on main' "${bot}"),$(issue 6 'core.yml is red on dev' somebody),$(issue 7 'core.yml is red on dev' "${bot}" "${e2e}\nCommit sha1")"
  RUNS="$(run 3 failure),$(run 2 failure)" JOBS="$(jobs 3 e2e-dev,failure,3,'The stack')"
  check "the same failure again is told once" "$(told "${s}" 3)" "${nothing}"
  JOBS="$(jobs 3 e2e-dev,failure,3,'Another step')"
  check "another step is a comment" "$(told "${s}" 3)" 'issue|comment|7|--repo|Org/core|--body|First failed: job `e2e-dev`, step `Another step` (failure). Commit sha3, https://run/3|'
  COMMENTS='{"body":"First failed: job `e2e-dev`, step `Another step` (failure).\nCommit sha2"}'
  check "once" "$(told "${s}" 3)" "${nothing}"

  RUNS="$(run 3 success),$(run 2 failure)"
  check "the next green run closes the bot's issue of this branch" "$(told "${s}" 3)" "$(closed 3)"
  RUNS="$(run 2 success push 2),$(run 1 success)"
  check "so does the red run, re-run to green" "$(told "${s}" 2)" "$(closed 2)"
  RUNS="$(run 3 failure),$(run 2 success push 2)" JOBS="$(jobs 3 e2e-dev,failure,3,'The stack')"
  check "an old run re-run to green does not" "$(told "${s}" 2)" "${nothing}"
  RUNS="$(run 3 - push 2),$(run 2 success)"
  check "nor while the newer red one is being re-run" "$(told "${s}" 2)" "${nothing}"
  RUNS="$(run 3 success pull_request),$(run 2 failure)" JOBS="$(jobs 2 e2e-dev,failure,3,'The stack')"
  check "nor a pull request's from dev into main" "$(told "${s}" 3)" "${nothing}"

  ISSUES="$(issue 6 'core.yml is red on dev' somebody)"
  RUNS="$(run 3 success)"
  check "a green run with no issue says nothing" "$(told "${s}" 3)" "${nothing}"
  RUNS="$(run 3 success),$(run 2 failure push 2)"
  check "nor does an old run re-run to red" "$(told "${s}" 2)" "${nothing}"
  RUNS="$(run 3 failure pull_request),$(run 2 success)" JOBS="$(jobs 3 e2e,failure,3)"
  check "nor a red pull request" "$(told "${s}" 3)" "${nothing}"

  RUNS="$(run 2 failure)" JOBS="$(jobs 2 e2e-dev,failure,3,'The stack')"
  for why in actions/runs/2 branch=dev /jobs issues\?; do
    check "no answer from ${why} fails the job, and nothing is written" "$(DOWN="${why}" told "${s}" 2)" failed
  done
  check "an issue that cannot be opened fails the job" "$(DOWN='issue create' told "${s}" 2)" failed

  check "every other workflow of the folder is watched" \
    "$(sed -n 's/^    workflows: \[\(.*\)\]$/\1/p' "${workflow}" | tr -d ' ' | tr ',' '\n' | sort)" \
    "$(for file in ../../.github/workflows/*.yml; do sed -n 's/^name: //p' "${file}" | grep . || echo "${file} has no name"; done | grep -vx failed-runs | sort)"
  check "on dev and main" "$(sed -n 's/^    branches: //p' "${workflow}")" '[dev, main]'
  check "not on the owner's runners" "$(sed -n 's/^    runs-on: //p' "${workflow}")" ubuntu-24.04
  check "issues is all it may write" "$(grep -E '^ +[a-z-]+: write' "${workflow}")" '      issues: write'
  check "only the number of the run that ended comes in" "$(sed -n '/^jobs:/,$p' "${workflow}" | grep -oE 'github\.event[a-z_.]*' | sort -u)" github.event.workflow_run.id
}

script="${PWD}/failed-runs.sh" workflow="${PWD}/../../.github/workflows/failed-runs.yml"
cases "${script}" "${workflow}"
[ "${failed}" = 0 ] || { echo "::error::${failed} failed-runs case(s) failed"; exit 1; }

mutate() { # mutate <what> <file> <sed>
  local by runs="${script}" reads="${workflow}"
  sed "$3" "$2" >"${work}/mutant"
  ! cmp -s "$2" "${work}/mutant" || { echo "::error::the mutation '$1' changes nothing"; exit 1; }
  if [ "$2" = "${script}" ]; then runs="${work}/mutant"; else reads="${work}/mutant"; fi
  ! by="$(QUIET=1 cases "${runs}" "${reads}")" || { echo "::error::no case fails when $1"; exit 1; }
  echo "red: $1 (${by})"
}
mutate "the list is believed about the run that ended" "${script}" 's/ | \[\$ended\] + \[\(.*\) | select(\.id != \$ended\.id)\]/ | [\1]/'
mutate "a pull request's run speaks for the branch" "${script}" 's/\.event != "pull_request"/true/'
mutate "the run that ended speaks for the branch" "${script}" 's/sort_by(-\.run_number)/sort_by(.id != $ended.id)/'
mutate "a replaced run is red" "${script}" 's/ != 0 \] || continue ;;/ != 0 ] || true ;;/'
mutate "a run out of time is passed over" "${script}" 's/^      \[ "$(jq .\.jobs | length.*/      continue ;;/'
mutate "a newer run in progress hides a red one" "${script}" 's/\[ "${attempt}" != 1 \] || continue/true/'
mutate "a re-run in progress lets an older run speak" "${script}" 's/\[ "${attempt}" != 1 \] || continue/continue/'
mutate "anybody's issue is ours" "${script}" 's/ and \.user\.login == "github-actions\[bot\]"//'
mutate "any issue of the bot is this one" "${script}" 's/\.title == \$title and //'
mutate "only the first page of issues is read" "${script}" '/^issue=/s/ --paginate//'
mutate "a green run leaves the issue open" "${script}" 's/gh issue close .*/true/'
mutate "a repeat is told" "${script}" 's/^if grep -qxF .*/if false; then/'
mutate "another failure is not told" "${script}" 's/^if grep -qxF .*/if true; then/'
mutate "what the comments told is forgotten" "${script}" 's/; gh api --paginate "${repo}\/issues\/${number}\/comments.*/)"/'
mutate "the last failed job is named" "${script}" 's/, \.completed_at)\[0\]/, .completed_at)[-1]/'
mutate "a cancelled job is named before a failed one" "${script}" 's/sort_by(\.conclusion != "failure", /sort_by(/'
mutate "a skipped job is named" "${script}" 's/ and \.conclusion != "skipped"//'
# With no PATH, so that no job's name can start a program.
mutate "a name is run" "${script}" 's/^line="\(.*\)"$/line="$(PATH=\/none; eval "echo \\"\1\\"")"/'
mutate "a run with no job breaks it" "${script}" 's/ else "no job started" end/ else error end/'
mutate "nobody is assigned" "${script}" 's/ --assignee "${ASSIGNEE}"//'
mutate "a failed answer is an empty one" "${script}" 's/^set -euo pipefail/set -u/'
mutate "a workflow is not watched" "${workflow}" 's/, nightly-audit,/,/'
mutate "main is not watched" "${workflow}" 's/\[dev, main\]/[dev]/'
mutate "it waits for the runners it reports on" "${workflow}" 's/runs-on: ubuntu-24.04/runs-on: [self-hosted, qvantera]/'
mutate "it may write contents" "${workflow}" 's/^      contents: read/      contents: write/'
mutate "it checks out the run that ended" "${workflow}" 's/^          persist-credentials: false/&\n          ref: ${{ github.event.workflow_run.head_sha }}/'
echo "failed-runs: all cases passed, every mutation failed them"
