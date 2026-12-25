#!/usr/bin/env bash
# A copy of qvantera-core's scripts/core/failed-runs.sh: change it there first.
# One open issue per workflow and branch whose last run is red, assigned to the owner, whom GitHub mails: opened
# by the first red run, commented on only when another job or step fails, closed by the next green run.
#
# The run that has just ended (RUN_ID) is only the reason to look: the branch's newest run decides, so an old run
# re-run to green does not close what a newer one broke. A pull request's runs say nothing of the branch.
#
# GitHub ends two kinds of run as `cancelled`. One that a newer push replaced while it waited has no job, and is
# passed over. One that has a job ran out of time, waited a day for a runner or was stopped by hand: its work is
# not done, so it is red.
#
# Env: GH_TOKEN (actions: read, issues: write), GITHUB_REPOSITORY, RUN_ID, ASSIGNEE.
set -euo pipefail

repo="repos/${GITHUB_REPOSITORY}"

ended="$(gh api "${repo}/actions/runs/${RUN_ID}")"
workflow="$(jq -r '.path | split("/")[-1]' <<<"${ended}")"
branch="$(jq -r .head_branch <<<"${ended}")"
title="${workflow} is red on ${branch}"

# The list is a search, which can be behind: the run that ended is taken as it was read by its id.
runs="$({ printf '%s\n' "${ended}"; gh api "${repo}/actions/workflows/${workflow}/runs?branch=${branch}&per_page=100"; } |
  jq -rs '.[0] as $ended | [$ended] + [.[1].workflow_runs[] | select(.id != $ended.id)]
    | map(select(.event != "pull_request")) | sort_by(-.run_number)[]
    | [.id, .status, .run_attempt, .head_sha, .html_url, .conclusion] | @tsv')"

verdict=''
while IFS=$'\t' read -r id status attempt sha url conclusion; do
  case "${status}:${conclusion}" in
    completed:cancelled)
      jobs="$(gh api "${repo}/actions/runs/${id}/jobs?per_page=100")"
      [ "$(jq '.jobs | length' <<<"${jobs}")" != 0 ] || continue ;;
    completed:*) ;;
    *)
      # A newer run that is not done yet does not hide a red one. A re-run has taken its verdict back.
      [ "${attempt}" != 1 ] || continue
      break ;;
  esac
  verdict="${conclusion}"
  break
done <<<"${runs}"
[ -n "${verdict}" ] || { echo "${workflow} on ${branch}: no run to judge by, or it is being re-run"; exit 0; }
echo "${workflow} on ${branch}: ${verdict} in ${url}"

# By its author too: anybody who may open an issue can give it this title.
issue="$(gh api --paginate "${repo}/issues?state=open&per_page=100" |
  jq -cs --arg title "${title}" 'first(.[][] | select(.title == $title and .user.login == "github-actions[bot]")) // empty')"
number="$(jq -r .number <<<"${issue}")"

if [ "${verdict}" = success ]; then
  [ -z "${issue}" ] || gh issue close "${number}" --repo "${GITHUB_REPOSITORY}" --comment "Green again at ${sha}: ${url}"
  exit 0
fi

# The first job to fail, and its step: the jobs after it mostly fail of it. GitHub keeps no step of a cancelled one.
failed="$(gh api "${repo}/actions/runs/${id}/jobs?per_page=100" | jq -r '
  [.jobs[] | select(.conclusion != "success" and .conclusion != "skipped")] | sort_by(.conclusion != "failure", .completed_at)[0]
  | if . then "job `\(.name)`" + ([.steps[] | select(.conclusion == "failure") | ", step `\(.name)`"][0] // "") else "no job started" end')"
[ "${verdict}" != cancelled ] || verdict="cancelled: it ran out of time, waited a day for a runner, or was stopped by hand"
line="First failed: ${failed} (${verdict})."
text="${line}
Commit ${sha}, ${url}"

if [ -z "${issue}" ]; then
  gh issue create --repo "${GITHUB_REPOSITORY}" --title "${title}" --assignee "${ASSIGNEE}" --body "${text}

The next green run closes this issue. Until then a comment here is another failure, not a repeat of this one."
  exit 0
fi
told="$(jq -r .body <<<"${issue}"; gh api --paginate "${repo}/issues/${number}/comments?per_page=100" --jq '.[].body')"
if grep -qxF -- "${line}" <<<"${told}"; then
  echo "told already in #${number}"
else
  gh issue comment "${number}" --repo "${GITHUB_REPOSITORY}" --body "${text}"
fi
