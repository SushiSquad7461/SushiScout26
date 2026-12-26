# Handoff: one approval for a release

- **Status:** The code is built, with a different design. See "Final design".
- **Decided by the user:** option A below, on 2026-12-26. Build it after 1.2.0.

## Goal

The user starts one workflow, and approves one time. They can approve at any
moment, also before the builds end, and from a phone. The Android app, the Windows
app, and the web app then finish with no more clicks.

Today, `release.yml` and `deploy-web.yml` are separate. Each one asks only after its
tests and builds end, about 5 minutes after the start.

## Why it works this way today

- GitHub asks for an approval when a job with a protected environment is ready to
  start. A job with `needs` is ready only after those jobs end.
- The approval protects the signing keys in the `release` environment, and the
  deploy credential of the `web` environment.
- `sign`, `sign-windows`, and `deploy` do not check out the repository.

## The design to start from

1. Add an `approve` job with no `needs`. It uses a new environment that has the
   required reviewer, accepts only `master`, and holds no secret.
2. `sign`, `sign-windows`, and `deploy` need `approve` and also the tests and the
   builds. A failed test still stops them.
3. Remove the required reviewer from `release` and `web`. Keep the `master` limit.
4. One run deploys the web app and drafts the release.

## Points to solve

- **The Google login.** Workload Identity Federation accepts only
  `deploy-web.yml`, `master`, and `web` (`scripts/deploy/setup_web_deploy.sh`). A
  deploy job in another file gets no token. The condition reads `workflow_ref`.
  Find out if this claim names the calling file or the called file for a reusable
  workflow, before you choose. A change in Google Cloud needs the user.
- **The setup script.** `setup_web_deploy.sh` puts the reviewer back on `web`, and it
  does not enable the workflow without that reviewer. Change it too.
- **The weaker protection.** After step 3, each workflow on `master` can read the
  keys with no approval. The user knows this. Find out if a `CODEOWNERS` review
  covers `.github/`, and if all people who can push need that review.
- **The order.** The web app goes live before the user publishes the draft release.
  Ask the user if that is right. It was so for 1.2.0.
- **A web deploy alone** must stay possible.
- **A pre-release.** Ask the user if a tag such as `v1.3.0-rc.1` also deploys the web
  app. It did for 1.2.0.
- **A second run.** `release.yml` has the concurrency group `release`, and
  `deploy-web.yml` cancels an older run. A waiting approval must not block a new run
  for long.
- **Android downloads.** On 2026-12-26, Maven Central refused a build with the error
  429. The user then needed a new run. Consider a retry. Do not add a cache.

## Rules

- Read "Android and Windows releases" and "The web app does NOT deploy
  automatically" in `CLAUDE.md`. This design changes the rule that keeps the
  approval on both environments. Change that text in the same pull request.
- Do not give the approval for the user, and do not change an environment or Google
  Cloud without their agreement.
- Do not add a checkout, a build step, or a cache to a job that reads a secret.
- The change touches signing and deploys, so run `/code-review high`.
- Update `docs/OPERATIONS.md`.

## Test

1. Use a pre-release tag, after the user agrees. A run signs apps and deploys the
   live web app.
2. Approve before the builds end. The run must finish with no more clicks.
3. Make a test fail on purpose, for example in a copy of the workflow with no secret.
   The sign and deploy jobs must not start.

## Final design

The user rejected step 3 of "The design to start from". The approval must stay on the
environment that holds the secrets, for one run of one workflow.

- `release.yml` does everything. An input selects "all apps" or "web app only".
  `deploy-web.yml` is gone.
- `sign`, `sign-windows`, and `deploy-web` use the `release` environment and have no
  `needs`. So they ask at the start of the run, and one approval covers all three.
- After the approval, their first step waits for the tests and the builds. It fails if
  one of them did not succeed.
- A re-run of one of these jobs asks for a new approval.
- The web app goes live before the user publishes the draft. A pre-release tag does not
  deploy the web app.

## Rollout

1. Merge the pull request.
2. Run `bash scripts/deploy/setup_web_deploy.sh google`. Before this step, no run can
   deploy the web app.
3. Run **release** with **web app only**, and approve it before the build ends.
4. Run **release** with a pre-release tag, and approve it before the builds end.
5. Delete the `web` environment. Nothing uses it.
