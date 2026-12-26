#!/usr/bin/env bash
# The one-time setup of the approval and of the web deploy, for release.yml and
# deploy-web.yml in .github/workflows. Read it before you run it. You can run each
# part again.
#
# Usage:
#   setup_web_deploy.sh google   Google Cloud. It needs `gcloud`, signed in as
#                                an owner of the project. Google Cloud Shell
#                                has `gcloud`.
#   setup_web_deploy.sh github   GitHub. It needs `gh`, signed in as a
#                                repository admin.
#
# It creates no key, and it holds no secret.
set -euo pipefail

project=sushiscout26-a8f5d
project_number=80003441956
repo=SushiSquad7461/SushiScout
# The ids stay the same after a rename. Nobody else can get them.
repo_id=1160455664
owner_id=40851216
# The person who approves each release and each deploy: originalhawk242.
reviewer_id=182174033
# Keep the next three names in step with web-deploy.yml.
pool=github-web-deploy
provider=github
account="github-web-deploy@$project.iam.gserviceaccount.com"

google() {
  gcloud services enable --project "$project" \
    cloudresourcemanager.googleapis.com \
    firebase.googleapis.com firebasehosting.googleapis.com \
    iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com

  gcloud iam service-accounts describe "$account" --project "$project" >/dev/null 2>&1 ||
    gcloud iam service-accounts create "${account%%@*}" --project "$project" \
      --display-name "GitHub Actions web deploy"

  # The only role of the account. It cannot read data, or deploy rules or
  # functions.
  gcloud projects add-iam-policy-binding "$project" \
    --member "serviceAccount:$account" --role roles/firebasehosting.admin \
    --condition None >/dev/null

  # Use this pool for this deploy only. The last command trusts each provider
  # of the pool.
  gcloud iam workload-identity-pools describe "$pool" --project "$project" \
    --location global >/dev/null 2>&1 ||
    gcloud iam workload-identity-pools create "$pool" --project "$project" \
      --location global --display-name "GitHub web deploy"

  # Google accepts a GitHub token only if all of these are true.
  local condition="assertion.repository_id == '$repo_id'"
  condition+=" && assertion.repository_owner_id == '$owner_id'"
  condition+=" && assertion.environment == 'web'"
  condition+=" && assertion.ref == 'refs/heads/master'"
  # `workflow_ref` names the file that a person started. `job_workflow_ref` names
  # the called file, which holds the deploy job.
  local files="$repo/.github/workflows"
  condition+=" && (assertion.workflow_ref == '$files/deploy-web.yml@refs/heads/master'"
  condition+=" || assertion.workflow_ref == '$files/release.yml@refs/heads/master')"
  condition+=" && assertion.job_workflow_ref == '$files/web-deploy.yml@refs/heads/master'"

  local verb=create-oidc
  if gcloud iam workload-identity-pools providers describe "$provider" \
    --project "$project" --location global --workload-identity-pool "$pool" >/dev/null 2>&1; then
    verb=update-oidc
  fi
  gcloud iam workload-identity-pools providers "$verb" "$provider" \
    --project "$project" --location global --workload-identity-pool "$pool" \
    --issuer-uri https://token.actions.githubusercontent.com \
    --attribute-mapping "google.subject=assertion.sub,attribute.repository_id=assertion.repository_id" \
    --attribute-condition "$condition"

  gcloud iam service-accounts add-iam-policy-binding "$account" \
    --project "$project" --role roles/iam.workloadIdentityUser \
    --member "principalSet://iam.googleapis.com/projects/$project_number/locations/global/workloadIdentityPools/$pool/attribute.repository_id/$repo_id" \
    >/dev/null

  echo "Google Cloud is ready."
}

# Usage: protect <environment> <reviewers as JSON>
# It replaces the rules of the environment, and keeps its secrets.
protect() {
  gh api --method PUT "repos/$repo/environments/$1" --input - >/dev/null <<EOF
{
  "reviewers": $2,
  "prevent_self_review": false,
  "can_admins_bypass": false,
  "deployment_branch_policy": { "protected_branches": false, "custom_branch_policies": true }
}
EOF
  if ! allowed_branches "$1" | grep -qx master; then
    gh api --method POST "repos/$repo/environments/$1/deployment-branch-policies" \
      -f name=master -f type=branch >/dev/null
  fi
  if [ "$(allowed_branches "$1")" != master ]; then
    echo "The $1 environment must accept only master. Correct it on GitHub." >&2
    exit 1
  fi
  if [ "$(gh api "repos/$repo/environments/$1" --jq .can_admins_bypass)" != false ]; then
    echo "Open https://github.com/$repo/settings/environments, select $1, and clear"
    echo "'Allow administrators to bypass configured protection rules'."
  fi
}

allowed_branches() {
  gh api "repos/$repo/environments/$1/deployment-branch-policies" --jq '.branch_policies[].name'
}

# Succeeds if the workflow on master needs the approval.
needs_approval() {
  gh api -H 'Accept: application/vnd.github.raw+json' \
    "repos/$repo/contents/.github/workflows/$1?ref=master" |
    grep -F 'uses: ./.github/workflows/approve.yml' >/dev/null
}

github() {
  # The one approval of a run. It holds no secret.
  protect approval "[{ \"type\": \"User\", \"id\": $reviewer_id }]"
  local reviewers
  reviewers="$(gh api "repos/$repo/environments/approval" --jq \
    '[.protection_rules[] | select(.type == "required_reviewers") | .reviewers[].reviewer.id] | join(" ")')"
  if [ "$reviewers" != "$reviewer_id" ]; then
    echo "The approval environment has no reviewer. Nothing else changed." >&2
    exit 1
  fi

  # These two hold the secrets. They lose their own reviewer, so do this only
  # after both workflows on master need the approval.
  if ! needs_approval release.yml || ! needs_approval deploy-web.yml; then
    echo "The new workflows are not on master. Merge them, then run this part again."
    exit 1
  fi
  protect release '[]'
  protect web '[]'

  if ! gh secret list --env web --repo "$repo" | grep '^SENTRY_AUTH_TOKEN' >/dev/null; then
    # `gh` asks for the value, so it does not go into your shell history.
    echo "Paste the Sentry auth token."
    gh secret set SENTRY_AUTH_TOKEN --env web --repo "$repo"
  fi

  gh workflow enable deploy-web.yml --repo "$repo"
  echo "GitHub is ready. One approval starts the sign jobs and the web deploy."
}

case "${1:-}" in
  google) google ;;
  github) github ;;
  *)
    echo "Usage: $0 google|github" >&2
    exit 2
    ;;
esac
