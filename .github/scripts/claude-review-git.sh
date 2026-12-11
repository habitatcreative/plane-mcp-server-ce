#!/usr/bin/env bash
# The only way the Claude review (.github/workflows/claude-review.yml) may run
# git: `claude-review-git.sh diff|log|show [args]`.
#
# The model has no Write or Edit tool, and this keeps it that way. Plain
# `git diff/log/show` take --output=<file>, which writes anywhere the runner
# can, so text injected through a PR could have the model overwrite a script
# that a later step runs with the job's write token. Options that write files
# or run external programs are refused here.
set -euo pipefail

sub="${1:-}"
case "$sub" in
    diff|log|show) shift ;;
    *) echo "claude-review-git.sh: only diff, log and show are allowed" >&2; exit 2 ;;
esac

for arg in "$@"; do
    case "$arg" in
        # --ou* also covers abbreviations of --output, which some git
        # versions accept.
        --ou*|--ext-diff*|--textconv*|--open-files-in-pager*|--paginate)
            echo "claude-review-git.sh: $arg is not allowed" >&2; exit 2 ;;
    esac
done

exec git --no-pager -c core.pager=cat -c diff.external= "$sub" --no-ext-diff "$@"
