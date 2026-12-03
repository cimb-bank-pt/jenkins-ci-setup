// The pipeline jobs (Job DSL). Each job reads its Jenkinsfile from GitHub (branch main).
// The Jenkinsfile itself sets the parameters and the webhook trigger (properties()), and the
// webhook relay calls each job by its name (token=<job name>).
def github = 'https://github.com/rdxtremeity-1'
def jobs = [
    [name: 'cloudrun-service-build-dev', repo: 'jenkins-ai-platform', script: 'Jenkinsfile-cloudrun-service-build',
     text: 'DEV build: tag X.Y.Z-dev on an app repo -> commit check -> image -> build report -> image PR on cloudrun-athena-dev.'],
    [name: 'cloudrun-service-build-prod', repo: 'jenkins-ai-platform', script: 'prod/Jenkinsfile-cloudrun-service-build',
     text: 'PROD promotion: tag X.Y.Z -> commit check -> the tested digest (no build) -> image PR on cloudrun-athena-prod.'],
    [name: 'cloudrun-deploy-dev', repo: 'jenkins-ai-platform', script: 'dev/Jenkinsfile-deploy-cloudrun',
     text: 'DEV deploy: merge on cloudrun-athena-dev -> Control Tower gate -> deploy (100%) -> eval.'],
    [name: 'cloudrun-deploy-prod', repo: 'jenkins-ai-platform', script: 'prod/Jenkinsfile-deploy-cloudrun',
     text: 'PROD deploy: merge on cloudrun-athena-prod -> gate -> 0% candidate -> eval + sanity -> switch.'],
    [name: 'terraform-agents', repo: 'aix-terraform-agents', script: 'Jenkinsfile',
     text: 'Agent identities: PR -> plan comment; merge -> plan -> Apply click -> apply -> manifest + Control Tower record.'],
]
jobs.each { j ->
    pipelineJob(j.name) {
        description(j.text)
        definition {
            cpsScm {
                scm {
                    git {
                        remote {
                            url("${github}/${j.repo}.git")
                            credentials('github-token')
                        }
                        branch('*/main')
                    }
                }
                scriptPath(j.script)
                lightweight(true)
            }
        }
    }
}
