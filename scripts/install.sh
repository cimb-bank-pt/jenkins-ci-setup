#!/usr/bin/env bash
# Run on a laptop with gcloud (IAP SSH). Puts the Jenkins setup on the VMs.
# The VMs must be running. Safe to run again.
#
#   bash scripts/install.sh [server] [agents]      (default: both)
#
#   server  copy jenkins/ + scripts/ to cimb-ci-server, run server-setup.sh there
#           (image build, secrets from Secret Manager, controller start with the config)
#   agents  run agent-setup.sh on each agent VM with its role and the controller's public key
set -euo pipefail

PROJECT=devx-cimb-ct-poc; ZONE=asia-southeast2-a
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SSH=(gcloud compute ssh --zone="${ZONE}" --project="${PROJECT}" --tunnel-through-iap --quiet)
AGENTS=(cimb-ci-agent-build:build cimb-ci-agent-deploy:deploy cimb-ci-agent-iac:iac cimb-ci-agent-deploy-prod:deploy)
if [[ $# -gt 0 ]]; then STEPS=("$@"); else STEPS=(server agents); fi

log() { echo "===> $*"; }

for step in "${STEPS[@]}"; do
  case "${step}" in
    server)
      log "cimb-ci-server: copy and run server-setup.sh"
      tar -C "${HERE}" -czf - jenkins scripts \
        | "${SSH[@]}" cimb-ci-server --command='rm -rf ~/jenkins-ci-setup && mkdir ~/jenkins-ci-setup && tar -xzf - -C ~/jenkins-ci-setup'
      "${SSH[@]}" cimb-ci-server --command='sudo bash ~/jenkins-ci-setup/scripts/server-setup.sh'
      ;;
    agents)
      PUBKEY="$("${SSH[@]}" cimb-ci-server --command='sudo cat /srv/jenkins-secrets/agent-ssh-key.pub' | tr -d '\r')"
      [[ "${PUBKEY}" == ssh-ed25519\ * ]] || { echo "no controller key: run 'install.sh server' first" >&2; exit 1; }
      for pair in "${AGENTS[@]}"; do
        vm="${pair%%:*}"; role="${pair#*:}"
        log "${vm}: agent-setup.sh ${role}"
        # Copy first, then run: apt-get must not read the rest of the script from stdin.
        "${SSH[@]}" "${vm}" --command='cat > /tmp/agent-setup.sh' < "${HERE}/scripts/agent-setup.sh"
        "${SSH[@]}" "${vm}" --command="sudo bash /tmp/agent-setup.sh ${role} '${PUBKEY}'"
      done
      ;;
    *) echo "usage: install.sh [server] [agents]" >&2; exit 1 ;;
  esac
done
