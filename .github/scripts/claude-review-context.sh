#!/usr/bin/env bash
# Prepares .claude-review/ for the Claude review (.github/workflows/claude-review.yml),
# so the model spends its turns reviewing instead of collecting context:
#
#   pr.md                 title, author and description: the PR's statement of intent
#   rules.md              review rules, read from the BASE branch so a PR can't
#                         rewrite the rules it is reviewed against
#   changed-files.txt     every file the PR changes (BASE...HEAD_SHA)
#   range.txt             what to review this run: the whole PR, or only the
#                         commits since the last review (see below)
#   range-files.txt       the files changed in that range
#   earlier-threads.json  the review bot's own unresolved threads on this PR
#
# Incremental review: each review's summary comment carries a hidden marker
# `<!-- claude-review sha=<head> ... -->`. When the newest marker's commit is an
# ancestor of HEAD_SHA, only <that sha>..HEAD_SHA is new, and the finders look at that
# range. A rebase or force-push breaks the ancestry and the whole PR is reviewed
# again. If the range changes no files (a merge of the base that touched none
# of the PR's files, a re-run on the same commit), range.txt says "none".
#
# Env: GH_TOKEN, REPO (owner/name), PR, BASE_REF (e.g. origin/develop), HEAD_SHA,
#      BOT_LOGIN (default github-actions)
set -euo pipefail
# Every git range uses HEAD_SHA, the PR's head commit, not HEAD: a
# pull_request checkout's HEAD is GitHub's synthetic merge commit, and mixing
# the two lists files the finders' diff doesn't show.

: "${REPO:?}" "${PR:?}" "${BASE_REF:?}" "${HEAD_SHA:?}"
BOT_LOGIN="${BOT_LOGIN:-github-actions}"
OWNER="${REPO%%/*}"
NAME="${REPO##*/}"
out=.claude-review
mkdir -p "$out"

gh pr view "$PR" --repo "$REPO" --json title,author,body,headRefName,baseRefName \
    --template '# {{.title}}

Author: {{.author.login}} · {{.headRefName}} → {{.baseRefName}}

{{.body}}
' > "$out/pr.md"

if git show "$BASE_REF:.github/claude-review/rules.md" > "$out/rules.md" 2>/dev/null; then
    echo "rules.md: from $BASE_REF"
else
    # First PR that adds the rules file: the base doesn't have it yet.
    cp .github/claude-review/rules.md "$out/rules.md"
    echo "rules.md: not on $BASE_REF yet, using the PR's copy"
fi

# Generated and vendored files are left out: lockfiles, build output,
# dependencies, minified bundles and ESLint's suppression baselines.
generated='(^|/)(package-lock\.json|yarn\.lock|pnpm-lock\.yaml|composer\.lock|uv\.lock|eslint-suppressions\.json)$|(^|/)(dist|build|\.next|node_modules|vendor)/|\.generated\.|\.min\.(js|css)$'
git diff --name-only --diff-filter=ACMRD "$BASE_REF...$HEAD_SHA" | grep -vE "$generated" > "$out/changed-files.txt" || true

# What the filter left out. The review lists these and reads any that look
# hand-written, so code can't hide under a build/, dist/ or vendor/ folder.
git diff --name-only --diff-filter=ACMRD "$BASE_REF...$HEAD_SHA" | grep -vxFf "$out/changed-files.txt" > "$out/filtered-files.txt" || true

last_sha=$(gh api "repos/$REPO/issues/$PR/comments" --paginate \
    --jq ".[] | select(.user.login == \"${BOT_LOGIN}[bot]\" or .user.login == \"$BOT_LOGIN\") | .body" \
    | grep -oE '<!-- claude-review sha=[0-9a-f]{40}' | tail -1 | grep -oE '[0-9a-f]{40}' || true)

if [[ -n "$last_sha" && "$last_sha" != "$HEAD_SHA" ]] && git merge-base --is-ancestor "$last_sha" "$HEAD_SHA" 2>/dev/null; then
    # Only the PR's own changes since the last review: files the range touches
    # that are also part of the PR (a merge of the base brings in others).
    git diff --name-only --diff-filter=ACMRD "$last_sha" "$HEAD_SHA" | grep -Fxf "$out/changed-files.txt" > "$out/range-files.txt" || true
    if [[ ! -s "$out/range-files.txt" ]]; then
        # The push changed only filtered (generated-looking) files of the PR:
        # review those rather than skip, as a full review does below.
        git diff --name-only --diff-filter=ACMRD "$last_sha" "$HEAD_SHA" | grep -Fxf "$out/filtered-files.txt" > "$out/range-files.txt" || true
    fi
    if [[ -s "$out/range-files.txt" ]]; then
        echo "incremental $last_sha..$HEAD_SHA" > "$out/range.txt"
    else
        echo "none (nothing in the PR's files changed since $last_sha)" > "$out/range.txt"
    fi
elif [[ -n "$last_sha" && "$last_sha" == "$HEAD_SHA" ]]; then
    # A re-run on an already reviewed commit: review the whole PR again.
    cp "$out/changed-files.txt" "$out/range-files.txt"
    echo "full $BASE_REF...$HEAD_SHA (re-run)" > "$out/range.txt"
else
    cp "$out/changed-files.txt" "$out/range-files.txt"
    echo "full $BASE_REF...$HEAD_SHA" > "$out/range.txt"
fi

if [[ ! -s "$out/range-files.txt" ]] && ! grep -q '^none' "$out/range.txt"; then
    # Every file was filtered out as generated. Review them anyway: the filter
    # is a guess, and a PR must not skip the review by looking generated.
    cp "$out/filtered-files.txt" "$out/range-files.txt"
    if [[ ! -s "$out/range-files.txt" ]]; then
        echo "none (the PR changes no files)" > "$out/range.txt"
    fi
fi

# small = at most 3 files and 60 changed lines in the range: one finder covers
# every area. Decided here, not by the model, which skipped finders when left
# to judge (first run on #1176).
size=large
if ! grep -q '^none' "$out/range.txt"; then
    range=$(awk '{print $2}' "$out/range.txt")
    files_in_range=()
    while IFS= read -r f; do files_in_range+=("$f"); done < "$out/range-files.txt"
    # A diff that fails leaves the PR large: more finders, never fewer.
    if numstat=$(git diff --numstat "$range" -- "${files_in_range[@]}" 2>/dev/null); then
        lines=$(awk '{a += ($1 == "-" ? 0 : $1) + ($2 == "-" ? 0 : $2)} END {print a + 0}' <<<"$numstat")
    else
        lines=999999
    fi
    files=$(wc -l < "$out/range-files.txt")
    if (( files <= 3 && lines <= 60 )); then size=small; fi
    echo "$size ($files files, $lines changed lines)" > "$out/size.txt"
fi

# The bot's unresolved threads, with every comment, so step 1 of the review can
# answer them without spending turns on API calls.
gh api graphql --paginate -f query="
query(\$endCursor: String) { repository(owner: \"$OWNER\", name: \"$NAME\") {
    pullRequest(number: $PR) {
      reviewThreads(first: 100, after: \$endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes { id isResolved isOutdated path line
          comments(first: 30) { nodes { author { login } body } } } } } } }" \
    --jq '.data.repository.pullRequest.reviewThreads.nodes[]' \
    | jq -s --arg bot "$BOT_LOGIN" '[ .[] | select(.isResolved | not)
        | select(.comments.nodes[0].author.login == $bot)
        | {id, path, line, isOutdated,
           comments: [.comments.nodes[] | {author: .author.login, body}]} ]' \
    > "$out/earlier-threads.json"

echo "range: $(cat "$out/range.txt")"
echo "changed files: $(wc -l < "$out/changed-files.txt"), in range: $(wc -l < "$out/range-files.txt" 2>/dev/null || echo 0)"
echo "open bot threads: $(jq length "$out/earlier-threads.json")"
