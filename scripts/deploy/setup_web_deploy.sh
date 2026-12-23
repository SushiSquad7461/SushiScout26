#!/usr/bin/env bash
# The one-time setup of .github/workflows/deploy-web.yml. Read it before you run
# it. You can run each part again.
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
# The person who approves each deploy: originalhawk242.
reviewer_id=182174033
# Keep the next three names in step with deploy-web.yml.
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
  condition+=" && assertion.workflow_ref == '$repo/.github/workflows/deploy-web.yml@refs/heads/master'"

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

github() {
  # Without the next two calls, any branch could use the environment, and no
  # person would approve.
  gh api --method PUT "repos/$repo/environments/web" --input - >/dev/null <<EOF
{
  "reviewers": [{ "type": "User", "id": $reviewer_id }],
  "prevent_self_review": false,
  "can_admins_bypass": false,
  "deployment_branch_policy": { "protected_branches": false, "custom_branch_policies": true }
}
EOF
  local branches
  branches="$(gh api "repos/$repo/environments/web/deployment-branch-policies" \
    --jq '.branch_policies[].name')"
  if ! grep -qx master <<<"$branches"; then
    gh api --method POST "repos/$repo/environments/web/deployment-branch-policies" \
      -f name=master -f type=branch >/dev/null
  fi

  # `gh` asks for the value, so it does not go into your shell history.
  echo "Paste the Sentry auth token."
  gh secret set SENTRY_AUTH_TOKEN --env web --repo "$repo"

  echo
  echo "Branches that can use the environment:"
  gh api "repos/$repo/environments/web/deployment-branch-policies" --jq '.branch_policies[].name'
  if [ "$(gh api "repos/$repo/environments/web" --jq .can_admins_bypass)" != false ]; then
    echo "Open https://github.com/$repo/settings/environments, select web, and clear"
    echo "'Allow administrators to bypass configured protection rules'."
  fi
  # A run that names a missing environment creates it with no protection. So
  # this script enables the workflow, after it sees the reviewer and the branch.
  local reviewers allowed
  reviewers="$(gh api "repos/$repo/environments/web" --jq \
    '[.protection_rules[] | select(.type == "required_reviewers") | .reviewers[].reviewer.id] | join(" ")')"
  allowed="$(gh api "repos/$repo/environments/web/deployment-branch-policies" \
    --jq '[.branch_policies[].name] | join(" ")')"
  if [ "$reviewers" != "$reviewer_id" ] || [ "$allowed" != master ]; then
    echo "The web environment is not protected. The workflow stays off." >&2
    exit 1
  fi
  if gh api -H 'Accept: application/vnd.github.raw+json' \
    "repos/$repo/contents/.github/workflows/deploy-web.yml?ref=master" |
    grep -q workload_identity_provider; then
    gh workflow enable deploy-web.yml --repo "$repo"
    echo "The deploy-web workflow is enabled."
  else
    echo "The new workflow is not on master. Merge it, then run this part again."
  fi
}

case "${1:-}" in
  google) google ;;
  github) github ;;
  *)
    echo "Usage: $0 google|github" >&2
    exit 2
    ;;
esac
