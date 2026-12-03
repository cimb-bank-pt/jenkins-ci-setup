#!/usr/bin/env bash
# Jenkins API helper, run ON cimb-ci-server (copy it there). The admin password stays on the server.
#   jenkins-api.sh build <job> [k=v ...]   start a build (with parameters when given), print its queue URL
#   jenkins-api.sh last <job>              number, result, building of the last build
#   jenkins-api.sh log <job> <n> [lines]   the last lines of the console log
#   jenkins-api.sh stop <job> <n>          abort a run (for example one waiting at an input step)
set -euo pipefail
P="$(sudo cat /srv/jenkins-secrets/jenkins-admin-password)"; J=http://localhost:8080; CK="$(mktemp)"; trap 'rm -f "$CK"' EXIT
crumb() { curl -s -c "$CK" -u "admin:$P" "$J/crumbIssuer/api/xml?xpath=concat(//crumbRequestField,\":\",//crumb)"; }
post() { local c; c="$(crumb)"; curl -s -o /dev/null -w '%{http_code}' -b "$CK" -u "admin:$P" -H "$c" -X POST "$@"; }
case "$1" in
  build)
    job="$2"; shift 2
    args=(); for kv in "$@"; do args+=(--data-urlencode "$kv"); done
    code="$(post ${args[@]+"${args[@]}"} "$J/job/$job/buildWithParameters")"
    # A job with no parameters yet (before its first run) takes only /build.
    [[ "$code" == 201 ]] || code="$(post "$J/job/$job/build")"
    echo "start: $code" ;;
  last) curl -s -u "admin:$P" "$J/job/$2/lastBuild/api/json?tree=number,result,building,duration" ; echo ;;
  log) curl -s -u "admin:$P" "$J/job/$2/$3/consoleText" | tail -n "${4:-40}" ;;
  stop) echo "stop: $(post "$J/job/$2/$3/stop")" ;;   # aborts the run (also a waiting input step)
esac
