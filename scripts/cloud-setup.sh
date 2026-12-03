#!/usr/bin/env bash
# Run on a laptop with gcloud. Creates what the Jenkins copy needs in Google Cloud.
# Safe to run again: every step looks first and creates only what is missing.
#
#   bash scripts/cloud-setup.sh
#
#   1 secrets  cimb-ci-github-webhook-secret, cimb-ci-jenkins-admin: random, never printed
#   2 access   ci-server may read cimb-tower-github-token and cimb-ci-jenkins-admin
#   3 relay    account ci-webhook-relay (reads only the webhook secret) and Cloud Run service
#              cimb-ci-webhook-relay: public URL, Direct VPC egress into cimb-ci-vpc
#   4 agents   cimb-ci-agent-iac (ct-iac, 10.60.0.5), cimb-ci-agent-deploy-prod (ct-deploy-prod, 10.60.0.6)
#   5 logs     log view athena-keyjob (only the LiteLLM key job's logs); ct-iac may read that
#              view and no other log, so the Terraform job can show the key job's lines
set -euo pipefail

PROJECT=devx-cimb-ct-poc; REGION=asia-southeast2; ZONE=asia-southeast2-a
HERE="$(cd "$(dirname "$0")/.." && pwd)"
G=(--project="${PROJECT}" --quiet)
RELAY_SA="ci-webhook-relay@${PROJECT}.iam.gserviceaccount.com"
SERVER_SA="ci-server@${PROJECT}.iam.gserviceaccount.com"

log() { echo "===> $*"; }

# secret <name>: create it with 32 random bytes (hex) when it does not exist.
secret() {
  if gcloud secrets describe "$1" "${G[@]}" >/dev/null 2>&1; then echo "     $1 exists"; return; fi
  openssl rand -hex 32 | tr -d '\n' | gcloud secrets create "$1" "${G[@]}" \
    --replication-policy=automatic --labels=team=athena-ai,purpose=ci --data-file=- >/dev/null
  echo "     $1 created"
}

# reader <secret> <account>: the account may read this one secret. A new account takes a few
# seconds to appear in IAM, so try again for up to a minute.
reader() {
  local _
  for _ in 1 2 3 4 5 6; do
    if gcloud secrets add-iam-policy-binding "$1" "${G[@]}" --member="serviceAccount:$2" \
         --role=roles/secretmanager.secretAccessor >/dev/null 2>&1; then
      echo "     ${2%@*} may read $1"; return
    fi
    sleep 10
  done
  echo "could not let $2 read $1" >&2; exit 1
}

# agent_vm <name> <account> <ip>: same shape as the build and deploy agents.
agent_vm() {
  if gcloud compute instances describe "$1" --zone="${ZONE}" "${G[@]}" >/dev/null 2>&1; then
    echo "     $1 exists"; return
  fi
  gcloud compute instances create "$1" --zone="${ZONE}" "${G[@]}" --machine-type=e2-standard-2 \
    --network-interface="subnet=cimb-ci-subnet,private-network-ip=$3,no-address" \
    --service-account="$2@${PROJECT}.iam.gserviceaccount.com" --scopes=cloud-platform \
    --image-family=debian-12 --image-project=debian-cloud \
    --boot-disk-size=30GB --boot-disk-type=pd-balanced \
    --shielded-secure-boot --shielded-vtpm --shielded-integrity-monitoring \
    --metadata=enable-oslogin=TRUE --labels=team=athena-ai,purpose=ci-agent >/dev/null
  echo "     $1 created ($2, $3)"
}

log "1 Secrets"
secret cimb-ci-github-webhook-secret
secret cimb-ci-jenkins-admin

log "2 Controller access"
reader cimb-tower-github-token "${SERVER_SA}"
reader cimb-ci-jenkins-admin "${SERVER_SA}"

log "3 Webhook relay"
gcloud iam service-accounts describe "${RELAY_SA}" "${G[@]}" >/dev/null 2>&1 \
  || gcloud iam service-accounts create ci-webhook-relay "${G[@]}" \
       --display-name="GitHub webhook relay (reads only the webhook secret)" >/dev/null
reader cimb-ci-github-webhook-secret "${RELAY_SA}"
# Public URL without Google sign-in (GitHub cannot send a Google token): the HMAC signature
# check in relay.py is the guard. Egress to private ranges only, through cimb-ci-vpc.
gcloud run deploy cimb-ci-webhook-relay "${G[@]}" --region="${REGION}" \
  --source="${HERE}/webhook-relay" \
  --service-account="${RELAY_SA}" \
  --network=cimb-ci-vpc --subnet=cimb-ci-subnet --vpc-egress=private-ranges-only \
  --ingress=all --no-invoker-iam-check \
  --set-secrets=WEBHOOK_SECRET=cimb-ci-github-webhook-secret:latest \
  --set-env-vars=JENKINS_URL=http://10.60.0.2:8080 \
  --cpu=1 --memory=256Mi --min-instances=0 --max-instances=2 --concurrency=20 --timeout=30 \
  --labels=team=athena-ai,purpose=ci-webhook-relay
URL="$(gcloud run services describe cimb-ci-webhook-relay "${G[@]}" --region="${REGION}" --format='value(status.url)')"
echo "     GitHub webhook URL: ${URL}/github"

log "4 Agent VMs"
agent_vm cimb-ci-agent-iac ct-iac 10.60.0.5
agent_vm cimb-ci-agent-deploy-prod ct-deploy-prod 10.60.0.6

log "5 Key job logs for the Terraform agent"
# The _Default sink of this project writes to the regional bucket ct-default, not to _Default.
VIEW="projects/${PROJECT}/locations/${REGION}/buckets/ct-default/views/athena-keyjob"
gcloud logging views describe athena-keyjob --bucket=ct-default --location="${REGION}" "${G[@]}" >/dev/null 2>&1 \
  || gcloud logging views create athena-keyjob --bucket=ct-default --location="${REGION}" "${G[@]}" \
       --description="Logs of the LiteLLM key job only (read by ct-iac)" \
       --log-filter='resource.type="cloud_run_job" AND resource.labels.job_name="athena-litellm-keyjob"' >/dev/null
gcloud projects add-iam-policy-binding "${PROJECT}" "${G[@]}" \
  --member="serviceAccount:ct-iac@${PROJECT}.iam.gserviceaccount.com" --role=roles/logging.viewAccessor \
  --condition="expression=resource.name == \"${VIEW}\",title=athena-keyjob-view-only-region" >/dev/null
echo "     ct-iac may read the log view athena-keyjob (and no other log)"

