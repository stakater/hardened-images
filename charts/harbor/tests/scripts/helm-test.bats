#!/usr/bin/env bats
# Script unit tests of chart/files/helm-test.sh against a stubbed curl: what
# each answer of Harbor's means, and that no password is printed.

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  T="$BATS_TEST_DIRNAME/../../chart/files/helm-test.sh"
  B="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$B"
  # The stub answers by URL: HEALTH for the health API; for users/current
  # ME when the password is the right one (secret-pw), else 401.
  cat >"$B/curl" <<'STUB'
#!/bin/sh
auth="" code_only=no url=""
while [ $# -gt 0 ]; do
  case $1 in
    -u) auth=$2; shift 2 ;;
    -w) code_only=yes; shift 2 ;;
    -o | -m) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
case $url in
  */api/v2.0/health)
    # HEALTH_FIRST: the first answer only (a part not yet seen healthy).
    if [ -n "${HEALTH_FIRST:-}" ] && [ ! -e "$BATS_TEST_TMPDIR/asked" ]; then
      : >"$BATS_TEST_TMPDIR/asked"; echo "$HEALTH_FIRST"; exit 0
    fi
    [ -n "${HEALTH:-}" ] || exit 7; echo "$HEALTH" ;;
  */api/v2.0/users/current)
    if [ "$auth" = "admin:secret-pw" ]; then
      [ "$code_only" = yes ] && { printf 200; exit 0; }
      echo "${ME:-{\"username\":\"admin\"}}"
    elif [ -n "${OPEN:-}" ]; then
      [ "$code_only" = yes ] && { printf 200; exit 0; }
      echo '{"username":"admin"}'
    else
      [ "$code_only" = yes ] && { printf 401; exit 0; }
      exit 22
    fi ;;
  *) exit 6 ;;
esac
STUB
  chmod +x "$B/curl"
  # No waiting for health in these cases but the one that asks for it.
  export PATH="$B:$PATH" CORE_URL=http://core HARBOR_ADMIN_PASSWORD=secret-pw HEALTH_WAIT=0 HEALTH_INTERVAL=0 BATS_TEST_TMPDIR
  ALL='{"status":"healthy","components":[{"name":"core","status":"healthy"},{"name":"database","status":"healthy"},{"name":"jobservice","status":"healthy"},{"name":"portal","status":"healthy"},{"name":"redis","status":"healthy"},{"name":"registry","status":"healthy"},{"name":"registryctl","status":"healthy"}]}'
}

@test "every part healthy, admin logs in, a wrong password is refused: passes" {
  HEALTH=$ALL run sh "$T"
  assert_success
  assert_output --partial "every part it checks are healthy"
  assert_output --partial "a wrong password is refused"
}

@test "Harbor unhealthy fails" {
  HEALTH='{"status":"unhealthy","components":[]}' run sh "$T"
  assert_failure
  assert_output --partial "not healthy"
}

@test "one part unhealthy fails, naming it" {
  HEALTH=${ALL/\"name\":\"redis\",\"status\":\"healthy\"/\"name\":\"redis\",\"status\":\"unhealthy\"} run sh "$T"
  assert_failure
  assert_output --partial "redis is not reported healthy"
}

@test "a part the health API leaves out fails" {
  HEALTH=${ALL/,\{\"name\":\"registryctl\",\"status\":\"healthy\"\}/} run sh "$T"
  assert_failure
  assert_output --partial "registryctl"
}

@test "no answer from the core fails" {
  HEALTH= run sh "$T"
  assert_failure
  assert_output --partial "did not answer"
}

@test "an admin login that is someone else fails" {
  HEALTH=$ALL ME='{"username":"guest"}' run sh "$T"
  assert_failure
  assert_output --partial "not admin"
}

@test "control: a Harbor that takes a wrong password fails the test" {
  HEALTH=$ALL OPEN=1 run sh "$T"
  assert_failure
  assert_output --partial "was not refused"
}

@test "the password is never printed" {
  HEALTH=$ALL run sh "$T"
  refute_output --partial secret-pw
}

@test "no password, no test" {
  HEALTH=$ALL HARBOR_ADMIN_PASSWORD= run sh "$T"
  assert_failure
}

@test "with the scanner on, Trivy must be healthy too" {
  HEALTH=$ALL HARBOR_PARTS="core trivy" run sh "$T"
  assert_failure
  assert_output --partial "trivy is not reported healthy"
  HEALTH=${ALL%]\}},{\"name\":\"trivy\",\"status\":\"healthy\"}]} HARBOR_PARTS="core trivy" run sh "$T"
  assert_success
}

@test "a part not yet healthy at the first answer, healthy at the next: passes (the health is asked again)" {
  HEALTH_FIRST=${ALL/\"name\":\"registry\",\"status\":\"healthy\"/\"name\":\"registry\",\"status\":\"unhealthy\"} HEALTH=$ALL HEALTH_WAIT=10 run sh "$T"
  assert_success
  assert_output --partial "every part it checks are healthy"
}

@test "... and with no time to ask again, the same first answer fails" {
  HEALTH_FIRST=${ALL/\"name\":\"registry\",\"status\":\"healthy\"/\"name\":\"registry\",\"status\":\"unhealthy\"} HEALTH=$ALL run sh "$T"
  assert_failure
  assert_output --partial "registry is not reported healthy"
}
