# Helpers for the functional tests of the four Flux images (load it from a
# test.bats). They drive flux-fixture, the Git, chart and webhook server
# smoke/deploy.sh runs in the namespace, with kubectl exec only.
#
# Every name a test makes carries its run's number, so a run never meets an
# earlier run's repository, chart or webhook (the smoke test runs each test
# twice in one namespace).

FIXTURE_URL="http://flux-fixture.$NS.svc.cluster.local:8080"

fixture() { # <shell script>: run it in the fixture server's container
  kubectl -n "$NS" exec -i deploy/flux-fixture -c server -- sh -ec "$1"
}

repo_init() { # <repo>: an empty repository, served at $FIXTURE_URL/git/<repo>.git, and its work tree
  fixture "
    git init -q --bare -b main /srv/git/$1.git
    git init -q -b main /srv/work/$1
    git -C /srv/work/$1 remote add origin /srv/git/$1.git"
}

put() { # <repo> <path>: write stdin to <path> in the repository's work tree
  fixture "mkdir -p \"\$(dirname /srv/work/$1/$2)\" && cat >/srv/work/$1/$2"
}

commit() { # <repo> <message>: commit the work tree, push it, print the commit
  fixture "
    cd /srv/work/$1
    git add -A
    git commit -q -m '$2'
    git push -q origin HEAD:main
    git rev-parse HEAD"
}

# chart_publish <repo> <chart> <version>: a chart that makes one ConfigMap,
# named after the release, with .Values.greeting; packaged, and listed in the
# index of the chart repository $FIXTURE_URL/charts/<repo>/.
chart_publish() {
  local repo=$1 chart=$2 version=$3
  fixture "
    d=/srv/charts/$repo
    mkdir -p \$d/src/$chart/templates
    printf 'apiVersion: v2\nname: $chart\nversion: $version\n' >\$d/src/$chart/Chart.yaml
    printf 'greeting: hello\n' >\$d/src/$chart/values.yaml
    printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: {{ .Release.Name }}\ndata:\n  greeting: {{ .Values.greeting | quote }}\n' >\$d/src/$chart/templates/configmap.yaml
    tar -C \$d/src -czf \$d/$chart-$version.tgz $chart
    digest=\$(sha256sum \$d/$chart-$version.tgz | cut -d' ' -f1)
    printf 'apiVersion: v1\nentries:\n  $chart:\n  - apiVersion: v2\n    name: $chart\n    version: $version\n    digest: %s\n    created: \"2026-12-13T00:00:00Z\"\n    urls: [$chart-$version.tgz]\ngenerated: \"2026-12-13T00:00:00Z\"\n' \$digest >\$d/index.yaml"
}

ready() { # <kind/name>: wait until Ready; on failure say why
  if ! kubectl -n "$NS" wait "$1" --for=condition=Ready --timeout="${TIMEOUT}s" >/dev/null 2>&1; then
    kubectl -n "$NS" get "$1" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}' >&2 || true
    return 1
  fi
}

not_ready() { # <kind/name>: wait until the controller says it is not Ready, and print why
  kubectl -n "$NS" wait "$1" --for=condition=Ready=false --timeout="${TIMEOUT}s" >/dev/null 2>&1 || return 1
  kubectl -n "$NS" get "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}'
}

until_jsonpath() { # <kind/name> <jsonpath> <value>: wait until the field has the value
  local deadline=$(($(date +%s) + TIMEOUT)) got
  while :; do
    got=$(kubectl -n "$NS" get "$1" -o jsonpath="$2" 2>/dev/null || true)
    [ "$got" = "$3" ] && return 0
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "$1 $2 is '$got' after ${TIMEOUT}s, expected '$3'" >&2
      return 1
    fi
    sleep 2
  done
}

until_gone() { # <kind/name>: wait until it does not exist
  local deadline=$(($(date +%s) + TIMEOUT))
  while kubectl -n "$NS" get "$1" >/dev/null 2>&1; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "$1 still exists after ${TIMEOUT}s" >&2
      return 1
    fi
    sleep 2
  done
}

reconcile() { # <kind/name>...: ask Flux to reconcile now, not at the next interval
  kubectl -n "$NS" annotate --overwrite "$@" "reconcile.fluxcd.io/requestedAt=$(date +%s)$RANDOM" >/dev/null
}

delete_run() { # <kinds>: delete this run's objects of these kinds while the controllers still run, and wait
  kubectl -n "$NS" delete "$1" -l "stakater.com/fn-run=$RUN" --ignore-not-found --wait=true --timeout="${TIMEOUT}s" >/dev/null 2>&1 || true
}
