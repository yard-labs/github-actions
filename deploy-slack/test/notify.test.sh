#!/usr/bin/env bash
# Runs notify.sh against saved job lists and checks the Slack message it builds.
set -uo pipefail
cd "$(dirname "$0")" || exit 1

export GITHUB_SERVER_URL=https://github.com GITHUB_REPOSITORY=acme/app GITHUB_RUN_ID=1 GITHUB_RUN_ATTEMPT=1
export SHA=abc1234def5678 SUBJECT="Add rewards page" DEPLOY_ENV=staging DRY_RUN=true
export CONFIG=deploy-slack.yml WARN_MISSING=true APPROVAL_CTA="Approve production" WEBHOOK_URL=""

RUN=https://github.com/acme/app/actions/runs/1
JOB=$RUN/job
COMMIT="<https://github.com/acme/app/commit/abc1234def5678|\`abc1234\`>"

fails=0
fail() { echo "FAIL [$1]: $2"; fails=$((fails + 1)); }

# expect <case> <jq filter on the payload> <expected text>
expect() {
  local got
  got=$(jq -r "$2" <<< "$payload")
  [ "$got" = "$3" ] || fail "$1" "$2"$'\n'"  expected: $(printf %q "$3")"$'\n'"  got:      $(printf %q "$got")"
}

run() { JOBS_FILE=fixtures/$1.json ../notify.sh 2> stderr.txt; }

payload=$(run success)
expect success '.text' "✅ Staging deployed abc1234"
expect success '.blocks[0].text.text' "*✅ Staging deployed*"$'\n'"$COMMIT Add rewards page"
expect success '.blocks[1].text.text' $'✅ backend\n✅ community\n✅ infra: n8n\n✅ rewards'
expect success '[.blocks[2].elements[] | .text.text + " " + .url] | join(", ")' \
  "Approve production $RUN, View deploy $RUN"
expect success '.blocks[2].elements[0].style' "primary"
grep -q '::warning::' stderr.txt && fail success "warned although every pattern matched"

payload=$(SUBJECT="Fix a < b & c" run app-failed)
expect app-failed '.blocks[0].text.text' "*❌ Staging deploy failed*"$'\n'"$COMMIT Fix a &lt; b &amp; c"
expect app-failed '.blocks[1].text.text' \
  "✅ backend"$'\n'"✅ community"$'\n'"⏭️ infra: n8n"$'\n'"❌ rewards <$JOB/23|logs>"$'\n'"❌ staging-web / setup <$JOB/21|logs>"
expect app-failed '[.blocks[2].elements[].text.text] | join(", ")' "View deploy"

payload=$(run ci-failed)
expect ci-failed '.blocks[0].text.text' "*❌ Staging: nothing deployed, CI failed*"$'\n'"$COMMIT Add rewards page"
expect ci-failed '.blocks[1].text.text' "❌ ci-web <$JOB/31|logs>"
expect ci-failed '[.blocks[2].elements[].text.text] | join(", ")' "View deploy"

out=$(run nothing)
[ -z "$out" ] || fail nothing "posted a message although no app ran: $out"
grep -q '::warning::' stderr.txt && fail nothing "warned about missing apps although nothing ran"

payload=$(CONFIG=missing.yml run success)
expect default-config '.blocks[1].text.text' \
  $'✅ staging-backend / deploy\n✅ staging-backend / migrate\n✅ staging-infra / Apply (n8n, staging)\n✅ staging-web / deploy (claim)\n✅ staging-web / deploy (host)'

printf 'apps:\n  - match: "^{env}-web / "\n  - match: "^{env}-mobile / "\n' > renamed.yml
payload=$(CONFIG=renamed.yml run success)
grep -q "::warning::.*\^staging-mobile / " stderr.txt || fail renamed "no warning for a pattern that matched no job"
expect renamed '.text' "✅ Staging deployed abc1234"
payload=$(CONFIG=renamed.yml WARN_MISSING=false run success)
grep -q '::warning::' stderr.txt && fail renamed "warned although warn_missing is false"
rm renamed.yml

out=$(DRY_RUN=false run success)
grep -q '::notice::' <<< "$out" || fail no-webhook "no notice when the webhook is empty"

rm -f stderr.txt
[ "$fails" -eq 0 ] && echo "deploy-slack: all checks passed"
exit "$fails"
