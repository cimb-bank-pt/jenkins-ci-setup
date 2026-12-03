#!/usr/bin/env bash
# Run on a laptop with gh (token with admin:repo_hook) and gcloud. Puts one webhook on every
# repository of webhook-relay/routes.json: URL <relay>/github, the shared secret, content
# type JSON. The secret goes from Secret Manager straight into the gh call; it is never printed.
# An existing webhook with the same URL is updated, so this is safe to run again.
#
#   bash scripts/github-webhooks.sh
set -euo pipefail

PROJECT=devx-cimb-ct-poc; REGION=asia-southeast2
HERE="$(cd "$(dirname "$0")/.." && pwd)"
URL="$(gcloud run services describe cimb-ci-webhook-relay --project="${PROJECT}" --region="${REGION}" \
  --format='value(status.url)')/github"
[[ "${URL}" == https://*/github ]] || { echo "the relay is not deployed (cloud-setup.sh)" >&2; exit 1; }

for repo in $(jq -r 'keys[] | select(startswith("_") | not)' "${HERE}/webhook-relay/routes.json"); do
  # The Terraform repo also needs pull_request (plan on the PR); the others only push.
  events='["push"]'; [[ "${repo}" == */aix-terraform-agents ]] && events='["push","pull_request"]'
  hook="$(gh api "repos/${repo}/hooks" --jq ".[] | select(.config.url == \"${URL}\") | .id" 2>/dev/null || true)"
  gcloud secrets versions access latest --secret=cimb-ci-github-webhook-secret --project="${PROJECT}" \
    | jq -Rn --arg url "${URL}" --argjson events "${events}" \
        '{name: "web", active: true, events: $events,
          config: {url: $url, content_type: "json", insecure_ssl: "0", secret: input}}' \
    | if [[ -n "${hook}" ]]; then
        gh api -X PATCH "repos/${repo}/hooks/${hook}" --input - --jq '"     \(.id) updated: \(.events | join(","))"'
      else
        gh api -X POST "repos/${repo}/hooks" --input - --jq '"     \(.id) created: \(.events | join(","))"'
      fi \
    | sed "s#^#${repo}#"
done
