#!/usr/bin/env bash
# Posts one Slack message for an environment's deploy: the commit, each app's
# result with logs linked on a failure, and a link to the run. It reads this
# run's job results, so it reports what actually happened, including CI that
# failed before anything deployed.
#
# Env (set by action.yml): DEPLOY_ENV, SHA, WEBHOOK_URL, APPROVAL_CTA, CONFIG,
# WARN_MISSING, DRY_RUN, JOBS_FILE, GH_TOKEN, plus GitHub's GITHUB_* variables.
# SUBJECT, when set, is used instead of looking up the commit (for the tests).
set -euo pipefail

run_url="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"
commit_url="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/commit/$SHA"

if [ -f "$CONFIG" ]; then
  mapping=$(yq -o=json '.' "$CONFIG")
else
  # No mapping file: one line per job whose name starts with the environment.
  mapping='{"apps": [{"match": "^{env}"}]}'
fi

if [ -n "${JOBS_FILE:-}" ]; then
  jobs=$(jq -c '.jobs' "$JOBS_FILE")
else
  jobs=$(gh api --paginate \
    "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/attempts/${GITHUB_RUN_ATTEMPT:-1}/jobs?per_page=100" \
    -q '.jobs[]' | jq -sc .)
fi

if [ -z "${SUBJECT+set}" ]; then
  SUBJECT=$(gh api "repos/$GITHUB_REPOSITORY/commits/$SHA" -q '.commit.message' 2> /dev/null | head -1) \
    || echo "::warning::deploy-slack: could not read commit $SHA; posting without its message."
fi

# Each job goes to the first app pattern it matches. Its app name is the
# pattern's `name`, else its `app` capture (through `aliases`), else the job
# name, with any `prefix` in front. A job of the environment that matches no
# pattern shows only if it failed.
apps=$(jq -c --arg e "$DEPLOY_ENV" --argjson cfg "$mapping" '
  def bad: . != "success" and . != "skipped";
  ($cfg.aliases // {}) as $aliases |
  [($cfg.apps // []) | to_entries[] | .value.match |= gsub("\\{env\\}"; $e)] as $rules |
  [ .[] as $j |
    (first($rules[] | select(.value.match as $m | $j.name | test($m))) // null) as $r |
    if $r then
      ($j.name | capture($r.value.match)) as $c |
      { rule: $r.key, conclusion: $j.conclusion, url: $j.html_url,
        app: (($r.value.prefix // "")
              + ($r.value.name // ($c.app | if . then $aliases[.] // . else null end) // $j.name)) }
    elif ($j.name | startswith($e)) and ($j.conclusion | bad) then
      { rule: null, conclusion: $j.conclusion, url: $j.html_url, app: $j.name }
    else empty end ]' <<< "$jobs")

lines=$(jq -r '
  def esc: gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");
  def icon: if . == "success" then "✅" elif . == "skipped" then "⏭️" else "❌" end;
  group_by(.app)[] |
  (map(select(.conclusion != "success" and .conclusion != "skipped")) | first) as $bad |
  if $bad then "❌ \($bad.app | esc) <\($bad.url)|logs>"
  else "\(.[0].conclusion | icon) \(.[0].app | esc)" end' <<< "$apps")

# A renamed job silently drops out of the message, so say which patterns
# matched nothing. Only when something deployed: otherwise every pattern misses.
if [ "$WARN_MISSING" = true ] && [ -n "$lines" ]; then
  jq -r --arg e "$DEPLOY_ENV" --argjson cfg "$mapping" '
    ([.[].rule] | unique) as $hit |
    ($cfg.apps // []) | to_entries[] | select(.key as $k | $hit | index($k) | not) |
    "::warning::deploy-slack: pattern \(.value.match | gsub("\\{env\\}"; $e) | tojson) matched no job."' \
    <<< "$apps" >&2
fi

preflight=$(jq -r --arg p "$(jq -r '.preflight_jobs // ""' <<< "$mapping")" '
  if $p == "" then empty else
    .[] | select(.name | test($p)) | select(.conclusion == "failure" or .conclusion == "timed_out") |
    "❌ \(.name) <\(.html_url)|logs>" end' <<< "$jobs")

title_env="$(tr '[:lower:]' '[:upper:]' <<< "${DEPLOY_ENV:0:1}")${DEPLOY_ENV:1}"
if [ -n "$preflight" ]; then
  status="❌ $title_env: nothing deployed, CI failed"
  body=$preflight
elif [ -z "$lines" ]; then
  echo "deploy-slack: nothing ran for $DEPLOY_ENV; no message." >&2
  exit 0
elif grep -q '^❌' <<< "$lines"; then
  status="❌ $title_env deploy failed"
  body=$lines
else
  status="✅ $title_env deployed"
  body=$lines
fi

buttons=$(jq -nc --arg u "$run_url" '[{type: "button", text: {type: "plain_text", text: "View deploy"}, url: $u}]')
if [ -n "$APPROVAL_CTA" ] && [[ "$status" == ✅* ]]; then
  buttons=$(jq -c --arg u "$run_url" --arg t "$APPROVAL_CTA" \
    '[{type: "button", style: "primary", text: {type: "plain_text", text: $t}, url: $u}] + .' <<< "$buttons")
fi

payload=$(jq -nc \
  --arg status "$status" --arg sha "${SHA:0:7}" --arg curl "$commit_url" \
  --arg subject "$SUBJECT" --arg body "$body" --argjson buttons "$buttons" '
  def esc: gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");
  { text: "\($status) \($sha)",
    blocks: [
      {type: "section", text: {type: "mrkdwn", text: "*\($status)*\n<\($curl)|`\($sha)`> \($subject | esc)"}},
      {type: "section", text: {type: "mrkdwn", text: $body}},
      {type: "actions", elements: $buttons}
    ] }')

if [ "$DRY_RUN" = true ]; then
  echo "$payload"
elif [ -z "$WEBHOOK_URL" ]; then
  echo "::notice::deploy-slack: webhook_url is empty; no Slack message sent."
else
  # The URL is the secret, so it goes to curl on stdin, never on the command line.
  curl -fsS --max-time 10 --retry 3 --retry-all-errors -H 'Content-Type: application/json' \
    -d "$payload" -K - > /dev/null <<< "url = \"$WEBHOOK_URL\""
fi
