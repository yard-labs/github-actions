# github-actions

[![CI](https://img.shields.io/github/actions/workflow/status/yard-labs/github-actions/release.yml?branch=main&label=ci)](https://github.com/yard-labs/github-actions/actions/workflows/release.yml?query=branch%3Amain) [![Latest release](https://img.shields.io/github/v/release/yard-labs/github-actions?sort=semver&label=latest)](https://github.com/yard-labs/github-actions/releases/latest)

Shared GitHub Actions from [Yard Labs](https://yardlabs.co) that any repo, in
any organisation, can adopt by adding a job:

| Action | What it does |
|---|---|
| [`yard-labs/github-actions/deploy-slack@v1`](#deploy-to-slack) | Posts one Slack message per environment after a deploy: the commit, ✅ or ❌ for each app with logs linked on a failure, and a link to the run. Plain Bash, `jq` and `gh`; no AI. |
| [`yard-labs/github-actions/pr-overview@v1`](#pr-overview-and-review) | Posts one comment explaining a PR as diagrams: components, schema, external connections, similar code elsewhere. Never posts twice on the same PR. Rules: `pr-overview/SKILL.md`. |
| [`yard-labs/github-actions/pr-review@v1`](#pr-overview-and-review) | Claude reviews the PR with inline comments and one summary review: requests changes on blockers and warnings, comments asking for human sign-off on risky or uncertain changes, and otherwise approves. Rules: `pr-review/SKILL.md`. |
| [`yard-labs/github-actions/.github/workflows/claude-review.yml@v1`](#the-ready-made-workflow) | Ready-made workflow running both review actions: the overview when a PR opens, then the review, and a re-review on `@claude review`. |

## Deploy to Slack

One message per environment after each deploy. It reads the results of this
run's jobs, so it reports what actually happened:

- **✅ Staging deployed:** every app succeeded. Optionally adds a button, such
  as "Approve production", linking to the run.
- **❌ Staging deploy failed:** at least one app failed, linked to its logs.
- **❌ Staging: nothing deployed, CI failed:** a CI or build job failed
  before anything deployed, linked to its logs.
- Nothing, when no deploy job ran.

Add a notify job per environment to the deploy workflow. It `needs` every job
it reports on, so it runs last; as a leaf job, a failed post never blocks a
deploy.

```yaml
notify-staging:
  needs: [ci, build, staging-web, staging-backend]
  if: ${{ !cancelled() }} # a run cancelled by a newer one posts nothing
  runs-on: ubuntu-latest
  timeout-minutes: 5
  permissions:
    contents: read
    actions: read # to list this run's jobs
  steps:
    - uses: actions/checkout@v7
      with:
        sparse-checkout: .github/deploy-slack.yml
    - uses: yard-labs/github-actions/deploy-slack@v1
      with:
        environment: staging
        webhook_url: ${{ secrets.SLACK_DEPLOY_WEBHOOK_URL }}
        approval_cta: Approve production
```

For production behind an approval, add `&& needs.approve.result == 'success'`
to the `if:` so a rejected approval posts nothing.

### Mapping jobs to apps

Without a mapping file, the message has one line per job whose name starts
with the environment. To group jobs into apps, add `.github/deploy-slack.yml`:

```yaml
apps:
  # "staging-web / deploy (host)" is the app "host", shown as "community"
  - match: '^{env}-web / deploy \((?<app>[^)]+)\)$'
  # every backend job is one app; any failure fails it
  - match: '^{env}-backend / '
    name: backend
  # "staging-infra / Apply (n8n, staging)" is "infra: n8n"
  - match: '^{env}-infra / Apply \((?<app>[^,]+),'
    prefix: 'infra: '
aliases: { host: community, claim: rewards }
# CI and build jobs that, if they fail, mean nothing deployed
preflight_jobs: '^(resolve|ci-|build-)'
```

- `match` is a regex against the job name as GitHub shows it (`<caller job> / <job>`
  for reusable workflows). `{env}` is replaced with the `environment` input.
- A job goes to the first pattern it matches. Its app is `name`, else the
  `app` capture (renamed through `aliases`), else the job name, with any
  `prefix` in front.
- An app with any failed job shows ❌. A skipped one shows ⏭️.
- A job of the environment that matches no pattern shows only if it failed.
- When a pattern matches no job, usually because a job was renamed, the run
  shows a warning. Turn this off with `warn_missing: false`.

### Inputs

| Input | Default | |
|---|---|---|
| `environment` | required | Replaces `{env}` and titles the message. |
| `sha` | `github.sha` | The deployed commit. |
| `webhook_url` | empty | When empty, writes a notice and posts nothing. |
| `approval_cta` | empty | Button text, shown only when every app succeeded. |
| `config` | `.github/deploy-slack.yml` | Path to the mapping file. |
| `warn_missing` | `true` | Warn when a pattern matches no job. |
| `dry_run` | `false` | Print the payload instead of posting. |
| `jobs_file` | empty | Read a saved jobs API response instead of calling the API. |
| `github_token` | `github.token` | Lists the run's jobs and reads the commit. |

### Slack setup

1. [Create a Slack app](https://api.slack.com/apps), turn on **Incoming
   Webhooks** and add a webhook to the channel. Its only scope is
   `incoming-webhook`.
2. Store the URL as the repo secret `SLACK_DEPLOY_WEBHOOK_URL`, or as an
   organisation secret shared with the repos that deploy.
3. To stop the GitHub app's default deploy messages in that channel, run
   `/github unsubscribe owner/repo` there.

The webhook URL is the secret: the action never prints it or puts it on a
command line. Slack posts are retried 3 times with a 10-second timeout.

Not included: approving from Slack (it needs an interactive app and a server,
so the button links to the run), and threading staging and production into
one Slack thread (it needs a bot token, not a webhook).

## PR overview and review

Both are advisory. Do not make either a required status check: a
non-deterministic reviewer as a merge gate blocks on its own flakiness and
teaches people to bypass it.

### Setup

- The [Claude GitHub App](https://github.com/apps/claude) installed on the repo.
- Auth, one of:
  - an `ANTHROPIC_API_KEY` secret; or
  - workload identity federation (no stored key): the
    `ANTHROPIC_FEDERATION_RULE_ID`, `ANTHROPIC_ORGANIZATION_ID`,
    `ANTHROPIC_SERVICE_ACCOUNT_ID` and `ANTHROPIC_WORKSPACE_ID` variables, on
    the repo or once for the whole organisation. The run exchanges its GitHub
    OIDC token for a short-lived Anthropic credential. The token's `sub` is the
    calling repo, so the federation rule must match on that, not on
    `job_workflow_ref`.

Repo-specific rules go in that repo's `CLAUDE.md` / `AGENTS.md`. The review
reads every one that governs a changed file.

### The ready-made workflow

Add `.github/workflows/claude-review.yml`:

```yaml
name: Claude review

on:
  pull_request:
    types: [opened, reopened, ready_for_review]
  issue_comment:
    types: [created]

concurrency:
  group: claude-review-${{ github.event.pull_request.number || github.event.issue.number }}
  cancel-in-progress: >-
    ${{ github.event_name == 'pull_request'
        || startsWith(github.event.comment.body, '@claude review')
        || startsWith(github.event.comment.body, '@claude re-review') }}

jobs:
  claude:
    uses: yard-labs/github-actions/.github/workflows/claude-review.yml@v1
    secrets: inherit # only needed for ANTHROPIC_API_KEY
    permissions:
      id-token: write
      contents: read
      pull-requests: write
```

### The actions on their own

Use them as steps in any job, on any trigger. Each needs a checkout of the PR
head with full history, and these job permissions: `contents: read`,
`pull-requests: write`, plus `id-token: write` for federation.

Review only, on every push to a PR:

```yaml
on:
  pull_request:
    types: [opened, synchronize, ready_for_review]

jobs:
  review:
    if: github.event.pull_request.draft == false
    runs-on: ubuntu-latest
    timeout-minutes: 20
    permissions:
      contents: read
      pull-requests: write
    steps:
      - uses: actions/checkout@v7
        with:
          fetch-depth: 0
      - uses: yard-labs/github-actions/pr-review@v1
        with:
          anthropic_api_key: ${{ secrets.ANTHROPIC_API_KEY }}
```

Overview only, when a `needs-overview` label is added:

```yaml
on:
  pull_request:
    types: [labeled]

jobs:
  overview:
    if: github.event.label.name == 'needs-overview'
    runs-on: ubuntu-latest
    timeout-minutes: 20
    permissions:
      id-token: write
      contents: read
      pull-requests: write
    steps:
      - uses: actions/checkout@v7
        with:
          fetch-depth: 0
      - uses: yard-labs/github-actions/pr-overview@v1
        with:
          anthropic_federation_rule_id: ${{ vars.ANTHROPIC_FEDERATION_RULE_ID }}
          anthropic_organization_id: ${{ vars.ANTHROPIC_ORGANIZATION_ID }}
          anthropic_service_account_id: ${{ vars.ANTHROPIC_SERVICE_ACCOUNT_ID }}
          anthropic_workspace_id: ${{ vars.ANTHROPIC_WORKSPACE_ID }}
```

Inputs, the same on both:

| Input | Default |
|---|---|
| `pr_number` | the event's PR (`pull_request` or a PR comment) |
| `github_token` | `github.token` |
| `anthropic_api_key` | empty |
| `anthropic_federation_rule_id`, `anthropic_organization_id`, `anthropic_service_account_id`, `anthropic_workspace_id` | empty |

`pr-overview` also outputs `posted`: `true` when it posted, `false` when an
overview was already there.

On an `issue_comment` trigger, check out `refs/pull/<n>/head`: the default
checkout there is the default branch, not the PR.

#### Re-review a PR

Start a new top-level comment beginning with `@claude review` or
`@claude re-review`. A reply inside an inline review thread does nothing, and
the phrase must lead the comment (`startsWith`, not `contains`). Pushing
commits does not re-review.

## Versions

Releases follow [semver](https://semver.org) and are tagged automatically on
every push to `main` from [conventional commit](https://www.conventionalcommits.org)
messages:

| Commit | Release |
|---|---|
| `fix:` or `perf:` | patch, `v1.2.3` → `v1.2.4` |
| `feat:` | minor, `v1.2.3` → `v1.3.0` |
| `feat!:`, any `type!:`, or a `BREAKING CHANGE:` footer | major, `v1.2.3` → `v2.0.0` |
| anything else (`docs:`, `chore:`, `ci:`…) | no release |

Pin one of:

- **`@v1`** (recommended): moves to the newest `v1.x.y`, so you get fixes and
  features but never a breaking change.
- **`@v1.2.3`**: never moves. Upgrade by hand.
- **`@main`**: every change as it lands. Only for trying out unreleased work.

## Changing it

- A change reaches every caller on `@v1` as soon as it is released, so mark
  anything that changes inputs, permissions or behaviour callers rely on as
  breaking (`!`). All the actions share one version, so a breaking change to
  any of them is a `v2` for all of them.
- The ready-made workflow calls the actions at `@v1`. When releasing a `v2`,
  update both `uses: yard-labs/github-actions/pr-...@v1` lines in the same commit.
- `deploy-slack/test/notify.test.sh` runs `notify.sh` against saved job lists
  in `deploy-slack/test/fixtures/` and checks the message. Add a fixture from a
  real run (`gh api repos/<repo>/actions/runs/<id>/jobs`) for each new case.
- Each review action copies its skill to `.review-skills/` on the runner, not
  `.claude/skills/`: `claude-code-action` replaces `.claude/` with the PR base
  branch's copy before Claude runs.
- `claude-code-action` exits without running Claude when the caller's workflow
  file differs from its default branch. A PR that edits a repo's
  `claude-review.yml` is therefore not reviewed.
- Keep the `@claude review` phrases in the callers' `concurrency` in step with
  the review job's `if`.
- `.github/workflows/ci.yml` runs on every PR and before every release:
  actionlint (with shellcheck), a shape check of every action, gitleaks over
  the full history, the versioning tests, and shellcheck plus the tests for
  `deploy-slack`. A red build is never tagged.
- `scripts/next-version.sh` decides each release. Use `ci:`, `docs:` or
  `chore:` for changes that should not release.

## Licence

MIT. The review skills adapt rules from other MIT-licensed projects; see the
attribution at the end of `pr-review/SKILL.md`.
