#!/usr/bin/env bash
# Run ON cimb-ci-server (sudo), from the copied jenkins-ci-setup folder. Builds the Jenkins
# image from jenkins/ and (re)starts the controller with the configuration as code.
# Safe to run again after a change of jenkins/casc or jenkins/plugins.txt.
#
#   sudo bash scripts/server-setup.sh
#
# Secrets (files in /srv/jenkins-secrets, mounted read-only at /run/secrets; never printed):
#   github-token            Secret Manager cimb-tower-github-token
#   jenkins-admin-password  Secret Manager cimb-ci-jenkins-admin
#   agent-ssh-key           made here once; its public key goes to every agent (agent-setup.sh)
# The VM account ci-server may read only these two secrets (cloud-setup.sh grants it).
set -euo pipefail

PROJECT=devx-cimb-ct-poc
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SECRETS=/srv/jenkins-secrets
JHOME=/srv/jenkins
AGENTS=(10.60.0.3 10.60.0.4 10.60.0.5 10.60.0.6)
IMAGE="cimb-jenkins:$(date -u +%Y%m%d%H%M)"
JENKINS_UID=1000  # the jenkins user in the official image

log() { echo "===> $*"; }

log "Secrets"
install -d -m 0700 -o "${JENKINS_UID}" -g "${JENKINS_UID}" "${SECRETS}"
for pair in github-token:cimb-tower-github-token jenkins-admin-password:cimb-ci-jenkins-admin; do
  file="${SECRETS}/${pair%%:*}"
  ( umask 077; gcloud secrets versions access latest --secret="${pair#*:}" --project="${PROJECT}" > "${file}.new" )
  mv "${file}.new" "${file}"
done
if [[ ! -s "${SECRETS}/agent-ssh-key" ]]; then
  ssh-keygen -q -t ed25519 -N '' -C jenkins-controller -f "${SECRETS}/agent-ssh-key"
fi
chown -R "${JENKINS_UID}:${JENKINS_UID}" "${SECRETS}"
chmod 0600 "${SECRETS}"/*

log "Jenkins home ${JHOME}"
if [[ -d "${JHOME}" && ! -f "${JHOME}/.configured-as-code" ]]; then
  # The setup-wizard home from 2 Dec: keep it aside, start clean.
  mv "${JHOME}" "${JHOME}.wizard-$(date -u +%Y%m%d)"
fi
install -d -m 0755 -o "${JENKINS_UID}" -g "${JENKINS_UID}" "${JHOME}" "${JHOME}/.ssh"
touch "${JHOME}/.configured-as-code"

log "Agent host keys (known_hosts: the controller trusts only these keys)"
: > "${JHOME}/.ssh/known_hosts.new"
for ip in "${AGENTS[@]}"; do
  if ssh-keyscan -T 5 -t ed25519 "${ip}" 2>/dev/null >> "${JHOME}/.ssh/known_hosts.new"; then
    echo "     ${ip}: key recorded"
  else
    echo "     ${ip}: not reachable (VM not created or stopped); run this script again later"
  fi
done
mv "${JHOME}/.ssh/known_hosts.new" "${JHOME}/.ssh/known_hosts"
chown -R "${JENKINS_UID}:${JENKINS_UID}" "${JHOME}"

log "Image ${IMAGE}"
docker build -q -t "${IMAGE}" -t cimb-jenkins:current "${HERE}/jenkins"

log "Controller"
docker rm -f jenkins >/dev/null 2>&1 || true
docker run -d --name jenkins --restart unless-stopped \
  -p 8080:8080 \
  -v "${JHOME}:/var/jenkins_home" \
  -v "${SECRETS}:/run/secrets:ro" \
  cimb-jenkins:current >/dev/null
for _ in $(seq 1 60); do
  code="$(curl -s -o /dev/null -w '%{http_code}' http://localhost:8080/login || true)"
  [[ "${code}" == 200 ]] && break
  sleep 5
done
[[ "${code}" == 200 ]] || { docker logs --tail 50 jenkins; echo "Jenkins did not start" >&2; exit 1; }
if docker logs jenkins 2>&1 | grep -iE "ConfiguratorException|casc.*(error|failed)"; then
  echo "Configuration as code reported errors (above)" >&2; exit 1
fi
echo "     Jenkins is up on :8080 with the configuration as code"
docker exec jenkins cat /usr/share/jenkins/ref/plugins-installed.txt | sed 's/^/     plugin /' | head -60

log "Public key for the agents (agent-setup.sh <role> '<key>')"
cat "${SECRETS}/agent-ssh-key.pub"
