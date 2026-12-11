#!/usr/bin/env bash
# The only write the Claude review may make to a review thread: a reply to one
# of its own threads. The review's allowlist permits this script instead of
# `gh api graphql`, which would let a prompt injection in the PR run any
# mutation (resolve threads, submit an approving review) with the job's
# pull-requests: write token. The script also refuses threads another author
# opened (a human's or CodeRabbit's) and replies containing an @mention, so a
# run can't be steered into summoning a bot.
#
# Usage: claude-review-reply.sh <thread id> <reply text>
# Env:   BOT_LOGIN (default github-actions)
set -euo pipefail
thread="${1:?thread id}"
body="${2:?reply text}"
BOT_LOGIN="${BOT_LOGIN:-github-actions}"

[[ "$thread" =~ ^PRRT_[A-Za-z0-9_-]+$ ]] || { echo "not a review thread id: $thread" >&2; exit 2; }
if grep -qE '(^|[^[:alnum:]`])@[[:alnum:]]' <<<"$body"; then
    echo "refused: the reply contains an @mention" >&2; exit 2
fi
author=$(gh api graphql -f query='query($t: ID!) { node(id: $t) { ... on PullRequestReviewThread { comments(first: 1) { nodes { author { login } } } } } }' \
    -f t="$thread" --jq '.data.node.comments.nodes[0].author.login // ""')
[[ "$author" == "$BOT_LOGIN" ]] || { echo "refused: thread $thread was opened by '$author', not the review" >&2; exit 2; }

gh api graphql \
    -f query='mutation($t: ID!, $b: String!) { addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $t, body: $b}) { comment { url } } }' \
    -f t="$thread" -f b="$body" --jq '.data.addPullRequestReviewThreadReply.comment.url'
