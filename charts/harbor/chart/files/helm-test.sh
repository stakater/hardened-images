#!/bin/sh
# The chart's helm test (charts/harbor, ADR-012 rule 42): what Harbor does,
# not only that it answers.
#   1. the core's health API reports Harbor and every part it checks healthy
#      (core, database, job service, portal, Redis, registry, registry
#      controller), each by name, asked again for up to HEALTH_WAIT seconds;
#   2. as admin (HARBOR_ADMIN_PASSWORD, from the Secret by reference), the
#      current user is admin;
#   3. control: the same request with a wrong password is refused (401).
# Gets CORE_URL and HARBOR_PARTS. No password is printed.
set -eu
core=${CORE_URL:?CORE_URL must be set}
pw=${HARBOR_ADMIN_PASSWORD:?HARBOR_ADMIN_PASSWORD must be set}
fail() {
  echo "helm-test: $*" >&2
  exit 1
}

# check_health: every part named healthy, or why not (the last answer).
check_health() {
  health=$(curl -fsS -m 10 "$core/api/v2.0/health") || { why="the core's health API did not answer"; return 1; }
  case $health in *'"status":"healthy"'*) ;; *) why="Harbor is not healthy: $health"; return 1 ;; esac
  # HARBOR_PARTS: the parts this release runs (trivy too when it is on).
  for part in ${HARBOR_PARTS:-core database jobservice portal redis registry registryctl}; do
    case $health in
      *'"name":"'"$part"'","status":"healthy"'*) ;;
      *) why="Harbor's $part is not reported healthy: $health"; return 1 ;;
    esac
  done
}
# Pods Ready is not yet the core's view of them: the core asks each part in
# turn, and a part that became Ready a moment ago (Trivy, run 53164361363) is
# reported unhealthy once. So the health is asked again, every
# HEALTH_INTERVAL seconds, for at most HEALTH_WAIT (default 120).
deadline=$(($(date +%s) + ${HEALTH_WAIT:-120}))
until check_health; do
  [ "$(date +%s)" -lt "$deadline" ] || fail "$why"
  sleep "${HEALTH_INTERVAL:-5}"
done
echo "helm-test: Harbor and every part it checks are healthy"

me=$(curl -fsS -m 10 -u "admin:$pw" "$core/api/v2.0/users/current") || fail "admin could not log in"
case $me in *'"username":"admin"'*) ;; *) fail "the current user is not admin: $me" ;; esac
echo "helm-test: admin logs in"

code=$(curl -s -m 10 -o /dev/null -w '%{http_code}' -u "admin:not-the-password" "$core/api/v2.0/users/current") || true
[ "$code" = 401 ] || fail "a wrong password was not refused (HTTP $code)"
echo "helm-test: a wrong password is refused"
