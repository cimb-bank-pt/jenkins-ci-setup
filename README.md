# jenkins-ci-setup

How the private Jenkins copy is built and how GitHub reaches it. The bank does not need this
part: its Bitbucket and Jenkins are inside its own network. Here the code host is GitHub (public
internet) and Jenkins has no external IP, so a small relay carries the webhooks in.

## Picture
```
GitHub: greeter-agent, ofin-agent, cloudrun-athena-dev, cloudrun-athena-prod, aix-terraform-agents
   │ webhook, body signed with the shared secret (X-Hub-Signature-256)
   ▼
Cloud Run cimb-ci-webhook-relay  (public URL /github, no Google sign-in: GitHub cannot send one)
   │ 1 signature check   2 repository -> jobs (routes.json)   3 same body to each job
   ▼ Direct VPC egress, private ranges only
cimb-ci-vpc 10.60.0.0/24  (no external IPs; Cloud NAT only for package downloads)
  10.60.0.2 cimb-ci-server   Docker: Jenkins controller, configuration as code, runs no builds
     │ SSH: one key, accepted only from 10.60.0.2; agent host keys pinned in known_hosts
     ├─ 10.60.0.3 cimb-ci-agent-build        ct-build        label athena-aiplatform-nonprod
     ├─ 10.60.0.4 cimb-ci-agent-deploy       ct-deploy-stg   label athena-deploy-nonprod
     ├─ 10.60.0.5 cimb-ci-agent-iac          ct-iac          label athena-iac-nonprod     (new)
     └─ 10.60.0.6 cimb-ci-agent-deploy-prod  ct-deploy-prod  label athena-deploy-prod     (new)
People open the Jenkins UI through IAP:
  gcloud compute start-iap-tunnel cimb-ci-server 8080 --local-host-port=localhost:8080 --zone=asia-southeast2-a
```

## Layout
| Path | What it is |
|---|---|
| `webhook-relay/relay.py`, `routes.json` | the relay (Starlette) and which jobs each repository starts |
| `webhook-relay/tests/` | signature, routing, ping, unknown repo, Jenkins down, body limit |
| `jenkins/Dockerfile`, `plugins.txt` | controller image: Jenkins 2.580.3 LTS (JDK 21) + plugins |
| `jenkins/casc/jenkins.yaml` | configuration as code: admin user, no anonymous access, 4 SSH agents, credentials `github-token` + `agent-ssh`, library `shared-library` |
| `jenkins/casc/jobs.groovy` | the 5 pipeline jobs (Job DSL), each reading its Jenkinsfile from GitHub |
| `scripts/cloud-setup.sh` | laptop: secrets, relay account + Cloud Run service, the 2 new agent VMs |
| `scripts/install.sh` | laptop: copies the setup to the VMs over IAP and runs the two scripts below |
| `scripts/server-setup.sh` | on the server: secrets from Secret Manager, agent key, known_hosts, image build, controller start |
| `scripts/agent-setup.sh` | on an agent: Temurin Java 21, git, uv, yq, jq (+ docker, pack / terraform by role), user `jenkins` |
| `scripts/github-webhooks.sh` | laptop: one webhook per repository (URL `<relay>/github`, the shared secret) |

## Jobs and webhooks
| Job | Jenkinsfile | Started by |
|---|---|---|
| `cloudrun-service-build-dev` | `jenkins-ai-platform/Jenkinsfile-cloudrun-service-build` | tag `X.Y.Z-dev` on an app repo |
| `cloudrun-service-build-prod` | `jenkins-ai-platform/prod/Jenkinsfile-cloudrun-service-build` | tag `X.Y.Z` on an app repo |
| `cloudrun-deploy-dev` | `jenkins-ai-platform/dev/Jenkinsfile-deploy-cloudrun` | merge on `cloudrun-athena-dev` |
| `cloudrun-deploy-prod` | `jenkins-ai-platform/prod/Jenkinsfile-deploy-cloudrun` | merge on `cloudrun-athena-prod` |
| `terraform-agents` | `aix-terraform-agents/Jenkinsfile` | PR and merge on `aix-terraform-agents` |

An app repo has one webhook; the relay sends it to both build jobs, and each job's regex
decides (`X.Y.Z-dev` or `X.Y.Z`). The relay ignores the query string that GitHub sends:
the signature covers the body only, so only `routes.json` sets the job and `appName`.

## Run order (piece 5)
1. Start the VMs: `gcloud compute instances start cimb-ci-server cimb-ci-agent-build cimb-ci-agent-deploy --zone=asia-southeast2-a --project=devx-cimb-ct-poc`
2. Create the GitHub repos `jenkins-ai-platform`, `cloudrun-athena-dev`, `cloudrun-athena-prod`, `aix-terraform-agents` and push them.
3. `bash scripts/cloud-setup.sh` (secrets, relay, 2 new agent VMs).
4. `bash scripts/install.sh` (server first, then the 4 agents).
5. Open the UI (IAP tunnel above). User `admin`; get the password in your own terminal:
   `gcloud secrets versions access latest --secret=cimb-ci-jenkins-admin --project=devx-cimb-ct-poc`
6. Run every job once with "Build Now". This first run registers the job's parameters and its
   webhook trigger. Build jobs answer "nothing to build", deploy jobs "nothing to deploy";
   `terraform-agents` plans main's last change: click "Abort" at the Apply prompt.
7. `bash scripts/github-webhooks.sh`. Each webhook in GitHub then shows a green "ping".

## Security
- Relay: HMAC-SHA256 check (constant-time); fixed routes; GitHub's query string ignored; 5 MB
  body limit; its account reads only the webhook secret; egress to private ranges only.
- Jenkins: no external IP; UI only through IAP; admin password in Secret Manager; no anonymous
  access; no sign-up; the controller runs no builds; the inbound agent port is off; changes in
  the UI are lost at restart (the files here are the truth).
- Agents: one Google account each, so a build cannot deploy and a deploy cannot build; SSH
  key accepted only from 10.60.0.2; every download pinned by SHA-256.
- Secrets never reach a laptop and are never printed: the scripts pipe them from Secret
  Manager into the place that uses them.

## Not checked yet
- The configuration as code has not run in a Jenkins yet. A local Jenkins check was blocked on
  the laptop. `server-setup.sh` stops with the log lines when JCasC reports an error.
- Pipeline files loaded with `load` run in the Groovy sandbox. A first run may ask for a
  script approval (Manage Jenkins > In-process Script Approval).
- The relay is not deployed. Direct VPC egress takes free IPs from `cimb-ci-subnet`.

## Local checks
```bash
(cd webhook-relay && uv run pytest && uv run ruff check .)
uvx --from shellcheck-py shellcheck --severity=warning scripts/*.sh
```
