#!/usr/bin/env bash
# Runs after the Claude review step (.github/workflows/claude-review.yml) and
# fails the review job when the review didn't land, so the gate can't pass a
# PR whose findings were never posted:
#
#   - no summary comment from THIS run carrying
#     `<!-- claude-review sha=<HEAD_SHA> ... -->` (the session ended early, ran
#     out of turns, or posted nothing), or
#   - fewer Critical/Major inline comments from this run than the summary's
#     `critical=` + `major=` counts (an inline post failed, e.g. a 422 for a
#     line outside the diff, and the action still exited green).
#
# "This run" = created at or after STARTED, so a re-run on the same commit
# can't borrow the previous run's summary or comments.
#
# When the summary landed but comments didn't, its marker is rewritten to
# `claude-review-incomplete`, so the next push reviews the whole range again
# instead of starting after a commit whose findings were lost.
#
# Env: GH_TOKEN, REPO, PR, HEAD_SHA, STARTED (ISO 8601 UTC),
#      BOT_LOGIN (default github-actions)
set -euo pipefail

: "${REPO:?}" "${PR:?}" "${HEAD_SHA:?}" "${STARTED:?}"
BOT_LOGIN="${BOT_LOGIN:-github-actions}"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
say() { echo "$*"; echo "$*" >> "$SUMMARY"; }
this_run='(.user.login == "'"$BOT_LOGIN"'[bot]" or .user.login == "'"$BOT_LOGIN"'") and .created_at >= "'"$STARTED"'"'

summary=$(gh api "repos/$REPO/issues/$PR/comments" --paginate \
    --jq ".[] | select($this_run) | select(.body | contains(\"<!-- claude-review sha=$HEAD_SHA\")) | {id, body}" \
    | jq -s 'last // empty')
if [[ -z "$summary" ]]; then
    say "❌ The review posted no summary for $HEAD_SHA in this run, so it didn't finish. Re-run the workflow."
    exit 1
fi
comment_id=$(jq -r .id <<<"$summary")
marker=$(jq -r .body <<<"$summary" | grep -oE "<!-- claude-review sha=${HEAD_SHA}[^>]*-->" | tail -1 || true)
if [[ -z "$marker" ]]; then
    say "❌ The summary for $HEAD_SHA has a malformed claude-review marker, so its counts can't be read. Re-run the workflow."
    exit 1
fi

num() { local v; v=$(grep -oE "$1=[0-9]+" <<<"$marker" | cut -d= -f2 || true); echo "${v:-0}"; }
counted=$(( $(num critical) + $(num major) ))

posted=$(gh api "repos/$REPO/pulls/$PR/comments" --paginate \
    --jq "[.[] | select($this_run) | select(.in_reply_to_id == null)
           | select(.original_commit_id == \"$HEAD_SHA\")
           | select(.body | test(\"^\\\\s*\\\\*\\\\*(Critical|Major)\\\\*\\\\*\"))] | length" \
    | jq -s 'add // 0')

say "Review summary for $HEAD_SHA: $marker"
say "New Critical/Major findings counted: $counted, posted inline: $posted"
if (( posted < counted )); then
    jq -r .body <<<"$summary" | sed 's/<!-- claude-review sha=/<!-- claude-review-incomplete sha=/' \
        | gh api -X PATCH "repos/$REPO/issues/comments/$comment_id" -F body=@- >/dev/null \
        || echo "::warning::Could not mark the summary incomplete; the next push may review only new commits."
    say "❌ The summary counts $counted new Critical/Major finding(s) but only $posted inline comment(s) landed. Some posts failed; re-run the workflow."
    exit 1
fi
