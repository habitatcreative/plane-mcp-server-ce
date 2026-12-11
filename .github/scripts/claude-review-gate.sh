#!/usr/bin/env bash
# The Claude review's merge gate (.github/workflows/claude-review.yml), ported
# from opti-next. Fails while the review for the PR's head commit hasn't
# finished successfully, or while a review thread the bot opened starts with
# **Critical** or **Major** and is still open. Minor and Nit never block.
#
# The review job itself fails when it posted fewer Critical/Major comments than
# its summary counted, or posted no summary for this commit, so "review
# succeeded" here means the findings really landed.
#
# A thread counts as closed when it is resolved, or when the bot's latest reply
# in it starts with "Fixed in" or "Not a problem:". The review can't resolve
# threads itself, so this script resolves those (RESOLVE=1), and the gate never
# depends on a resolve call that may fail.
#
# Env: GH_TOKEN, REPO (owner/name), PR (number), HEAD_SHA,
#      WAIT_MINUTES (optional, default 50), BOT_LOGIN (default github-actions),
#      RESOLVE (optional, 1 = resolve threads the bot marked closed),
#      THREADS_JSON (optional, test input instead of the API)
set -euo pipefail

: "${REPO:?}" "${PR:?}" "${HEAD_SHA:?}"
WAIT_MINUTES="${WAIT_MINUTES:-50}"
BOT_LOGIN="${BOT_LOGIN:-github-actions}"
OWNER="${REPO%%/*}"
NAME="${REPO##*/}"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"

say() { echo "$*"; echo "$*" >> "$SUMMARY"; }

# GitHub's API returns the odd 502; retry reads so one blip doesn't fail the gate.
gh_retry() {
    local attempt out
    for attempt in 1 2 3 4; do
        if out=$(gh "$@"); then
            printf '%s\n' "$out"
            return 0
        fi
        echo "gh $1 failed (attempt $attempt), retrying" >&2
        sleep $(( attempt * 5 ))
    done
    return 1
}

# 1. The review job for this exact commit must have finished successfully.
if [[ -z "${THREADS_JSON:-}" ]]; then
    deadline=$(( $(date +%s) + WAIT_MINUTES * 60 ))
    while :; do
        run=$(gh_retry api "repos/$REPO/actions/workflows/claude-review.yml/runs?head_sha=$HEAD_SHA&event=pull_request&per_page=20" \
            --jq '[.workflow_runs[]] | sort_by(.created_at) | last | {status, id, html_url}')
        run_id=$(jq -r '.id // ""' <<<"$run")
        url=$(jq -r '.html_url // ""' <<<"$run")
        review=""
        if [[ -n "$run_id" ]]; then
            review=$(gh_retry api "repos/$REPO/actions/runs/$run_id/jobs" \
                --jq '[.jobs[] | select(.name == "review")] | last | ((.status // "none") + ":" + (.conclusion // ""))')
        fi
        case "$review" in
            completed:success) break ;;
            completed:skipped)
                say "❌ The Claude review was skipped for $HEAD_SHA ($url). It runs only for non-draft PRs from branches in this repo."
                exit 1 ;;
            completed:*)
                say "❌ The Claude review for $HEAD_SHA ended with: ${review#completed:} ($url). Re-run it, then re-run this check."
                exit 1 ;;
        esac
        if (( $(date +%s) > deadline )); then
            say "❌ No finished Claude review for $HEAD_SHA after $WAIT_MINUTES minutes (latest: ${review:-none} $url)."
            exit 1
        fi
        sleep 20
    done
fi

# 2. No open Critical or Major thread from the review bot (all pages).
threads=${THREADS_JSON:-}
[[ -n "$threads" ]] || threads=$(gh_retry api graphql --paginate -f query="
query(\$endCursor: String) { repository(owner: \"$OWNER\", name: \"$NAME\") {
    pullRequest(number: $PR) {
      reviewThreads(first: 100, after: \$endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes { id isResolved path line
          comments(first: 50) { nodes { author { login } body url } } } } } } }" \
    --jq '.data.repository.pullRequest.reviewThreads.nodes[]' | jq -s '.')

bot_threads=$(jq --arg bot "$BOT_LOGIN" '[ .[]
    | select(.isResolved | not)
    | select(.comments.nodes[0].author.login == $bot)
    | (.comments.nodes[0]) as $first
    | ([.comments.nodes[1:][] | select(.author.login == $bot)] | last) as $reply
    | {id, where: "\(.path):\(.line // "?")", url: $first.url,
       severity: ($first.body | capture("^\\s*\\*\\*(?<s>Critical|Major|Minor|Nit)\\*\\*").s // "other"),
       closed: (($reply.body // "") | test("^\\s*(Fixed in|Not a problem:)"; "i"))} ]' <<<"$threads")

if [[ "${RESOLVE:-0}" == "1" ]]; then
    for id in $(jq -r '.[] | select(.closed) | .id' <<<"$bot_threads"); do
        if gh api graphql -f query='mutation($t: ID!) { resolveReviewThread(input: {threadId: $t}) { thread { isResolved } } }' \
            -f t="$id" >"${RUNNER_TEMP:-/tmp}/resolve.out" 2>&1; then
            echo "Resolved $id (the review marked it fixed or not a problem)."
        else
            echo "::warning::Could not resolve thread $id; it no longer blocks either way. $(tr '\n' ' ' <"${RUNNER_TEMP:-/tmp}/resolve.out" | cut -c1-300)"
        fi
    done
fi

blocking=$(jq '[ .[] | select(.closed | not) | select(.severity == "Critical" or .severity == "Major") ]' <<<"$bot_threads")
count=$(jq 'length' <<<"$blocking")
if (( count > 0 )); then
    say "❌ $count open Critical/Major Claude finding(s). Fix them and push (the next review confirms the fix), or reply with the reason it isn't a problem and resolve the thread, then re-run this check."
    jq -r '.[] | "- \(.severity) — \(.where) — \(.url)"' <<<"$blocking" | tee -a "$SUMMARY"
    exit 1
fi
say "✅ Claude review finished for $HEAD_SHA and no Critical/Major finding is open."
