#!/usr/bin/env bash
# Open an issue that tells the repo owner a config refresh reached main.
# GitHub emails the owner about it, because github-actions[bot] is the author.
# Called by the notify-refresh job in .github/workflows/ci.yml, which sets:
#   RESULTS         results of the other jobs, space-separated
#   COMMIT_MESSAGE  head commit message (push events; untrusted text)
#   COMPARE_URL     compare link (push events)
#   GH_TOKEN        token with issues: write
# The GITHUB_* variables are set by Actions.
set -euo pipefail

outcome="CI passed"
[ -n "${RESULTS:-}" ] || outcome="CI result unknown"
for result in ${RESULTS:-}; do
    case "$result" in
        success) ;;
        failure) outcome="CI FAILED"; break ;;
        *) outcome="CI did not finish" ;;
    esac
done

if [ "$GITHUB_EVENT_NAME" = workflow_dispatch ]; then
    subject="[TEST] Config refresh notification"
    intro="This is a test notification. Nothing was pushed."
    message="(test: the commit message goes here)"
    compare="(test: none)"
else
    # A carriage return would end the line, and so the code block, in Markdown.
    message=$(printf '%s' "$COMMIT_MESSAGE" | tr -d '\r')
    subject=${message%%$'\n'*}
    intro="A config refresh was pushed to main."
    compare=$COMPARE_URL
fi

# Indented, the message is a code block whatever it contains, so an @name in it
# notifies nobody. GitHub limits a body to 65536 characters and a title to 256.
quoted=$(printf '%s\n' "$message" | sed 's/^/    /')
body="@$GITHUB_REPOSITORY_OWNER $intro

- Result: $outcome
- Changes: $compare
- CI run: $GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID

Commit message:

${quoted:0:60000}

This issue is only a notification. You can close it."

# -f sends the value as is; -F would read a value that starts with @ as a file.
gh api --method POST "repos/$GITHUB_REPOSITORY/issues" \
    -f "title=${subject:0:200}: $outcome" \
    -f "body=$body" \
    -f "assignees[]=$GITHUB_REPOSITORY_OWNER" \
    --jq .html_url
