#!/usr/bin/env bash
# Run ON one agent VM (sudo). Installs the tools of its role and the jenkins user that the
# controller logs in as (SSH key from cimb-ci-server only). Safe to run again.
#
#   sudo bash agent-setup.sh build|deploy|iac '<controller public key>'
#
#   build   ct-build        git, java 21, docker, pack, uv, yq, jq, gcloud
#   deploy  ct-deploy-stg / ct-deploy-prod   git, java, uv, yq, jq, gcloud
#   iac     ct-iac          git, java, uv, terraform, gcloud
# Every download is checked against a pinned SHA-256.
set -euo pipefail

ROLE="${1:-}"; PUBKEY="${2:-}"
[[ "${ROLE}" =~ ^(build|deploy|iac)$ && "${PUBKEY}" == ssh-ed25519\ * ]] \
  || { echo "usage: sudo bash agent-setup.sh build|deploy|iac '<ssh-ed25519 public key>'" >&2; exit 1; }
CONTROLLER_IP=10.60.0.2

JAVA_VERSION=21.0.13.1+2; JAVA_SHA=18f44fab9065217f3ba61d0eef8a7b5f3c3713aa7293001b0d4ac10ede3850f0
UV_VERSION=0.12.12;      UV_SHA=ab9b309d4586403f024e100abaceb396616e178a553e2500c36087d180f09509
YQ_VERSION=v4.44.3;      YQ_SHA=a2c097180dd884a8d50c956ee16a9cec070f30a7947cf4ebf87d5f36213e9ed7
JQ_VERSION=1.7.1;        JQ_SHA=5942c9b0934e510ee61eb3e30273f1b3fe2590df93933a93d7c58b81d19c8ff5
PACK_VERSION=v0.40.11;   PACK_SHA=280a53ff6526f1aa26cc903b5c5aab515afef25e3d7abac977fe193331d3b301
TF_VERSION=1.9.8;        TF_SHA=186e0145f5e5f2eb97cbd785bc78f21bae4ef15119349f6ad4fa535b83b10df8

log() { echo "===> $*"; }
tmp="$(mktemp -d)"; trap 'rm -rf "${tmp}"' EXIT

# fetch <url> <sha256> <file>: download and check, or stop.
fetch() {
  curl -sSfL -o "${tmp}/$3" "$1"
  echo "$2  ${tmp}/$3" | sha256sum -c --quiet - || { echo "checksum mismatch: $1" >&2; exit 1; }
}

log "Packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq git curl ca-certificates unzip >/dev/null
[[ "${ROLE}" != build ]] || apt-get install -y -qq docker.io >/dev/null
command -v gcloud >/dev/null || { echo "gcloud is missing (Debian GCE images have it)" >&2; exit 1; }

# Jenkins 2.580 agents need Java 21; Debian 12 has only 17, so: Eclipse Temurin 21 (JRE).
log "Java ${JAVA_VERSION} (Temurin JRE)"
java_file="OpenJDK21U-jre_x64_linux_hotspot_${JAVA_VERSION/+/_}.tar.gz"
fetch "https://github.com/adoptium/temurin21-binaries/releases/download/jdk-${JAVA_VERSION/+/%2B}/${java_file}" "${JAVA_SHA}" jre.tgz
rm -rf /opt/java/temurin-21 && mkdir -p /opt/java/temurin-21
tar -xzf "${tmp}/jre.tgz" -C /opt/java/temurin-21 --strip-components=1
ln -sf /opt/java/temurin-21/bin/java /usr/local/bin/java

if [[ "${ROLE}" != iac ]]; then
  log "yq ${YQ_VERSION}, jq ${JQ_VERSION}"
  fetch "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_amd64" "${YQ_SHA}" yq
  fetch "https://github.com/jqlang/jq/releases/download/jq-${JQ_VERSION}/jq-linux-amd64" "${JQ_SHA}" jq
  install -m 0755 "${tmp}/yq" "${tmp}/jq" /usr/local/bin/
fi

log "uv ${UV_VERSION}"
fetch "https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/uv-x86_64-unknown-linux-gnu.tar.gz" "${UV_SHA}" uv.tgz
tar -xzf "${tmp}/uv.tgz" -C "${tmp}"
install -m 0755 "${tmp}/uv-x86_64-unknown-linux-gnu/uv" "${tmp}/uv-x86_64-unknown-linux-gnu/uvx" /usr/local/bin/

if [[ "${ROLE}" == build ]]; then
  log "pack ${PACK_VERSION}"
  fetch "https://github.com/buildpacks/pack/releases/download/${PACK_VERSION}/pack-${PACK_VERSION}-linux.tgz" "${PACK_SHA}" pack.tgz
  tar -xzf "${tmp}/pack.tgz" -C "${tmp}"
  install -m 0755 "${tmp}/pack" /usr/local/bin/
fi

if [[ "${ROLE}" == iac ]]; then
  log "terraform ${TF_VERSION} (same as the Cloud Build pipelines: same state format)"
  fetch "https://releases.hashicorp.com/terraform/${TF_VERSION}/terraform_${TF_VERSION}_linux_amd64.zip" "${TF_SHA}" tf.zip
  unzip -o -q "${tmp}/tf.zip" terraform -d "${tmp}"
  install -m 0755 "${tmp}/terraform" /usr/local/bin/
fi

log "User jenkins (SSH from the controller ${CONTROLLER_IP} only)"
id jenkins >/dev/null 2>&1 || useradd -m -s /bin/bash jenkins
[[ "${ROLE}" != build ]] || usermod -aG docker jenkins
install -d -m 0700 -o jenkins -g jenkins /home/jenkins/.ssh /home/jenkins/agent
echo "from=\"${CONTROLLER_IP}\",no-agent-forwarding,no-port-forwarding,no-X11-forwarding,no-pty ${PUBKEY}" \
  > /home/jenkins/.ssh/authorized_keys
chown jenkins:jenkins /home/jenkins/.ssh/authorized_keys
chmod 0600 /home/jenkins/.ssh/authorized_keys

log "Versions"
java -version 2>&1 | head -1
git --version
for tool in gcloud uv yq jq pack terraform docker; do
  command -v "${tool}" >/dev/null && echo "${tool}: $("${tool}" --version 2>&1 | head -1)"
done
echo "Google account of this VM: $(curl -s -H 'Metadata-Flavor: Google' http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/email)"
