#!/usr/bin/env bats
# Script tests of chart/files/bootstrap.sh (story C.4 step 4): harbor-config's
# bootstrap Job, against a fake Harbor API (lib/curl-stub). Each branch: Harbor
# not up yet, then up; a project missing (created) or there (its visibility
# set); a robot missing (created), or there (its permissions set), and its
# secret always set from its Secret; every failure fails the run; the admin
# password never on a command line; a second run against the state the first
# left makes the same calls, so it changes nothing Harbor does not already have.

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  S="$BATS_TEST_DIRNAME/../../chart/files/bootstrap.sh"
  D=$BATS_TEST_TMPDIR
  mkdir -p "$D/bin" "$D/stub" "$D/robots" "$D/work"
  cp "$BATS_TEST_DIRNAME/lib/curl-stub" "$D/bin/curl"
  printf 'Adm1n-pass"word\n' >"$D/admin"
  printf 'Pull-Secret-1\n' >"$D/robots/customer-a"
  : >"$D/projects"
  : >"$D/robots.txt"
  export PATH="$D/bin:$PATH" STUB_DIR="$D/stub" HARBOR_URL=http://harbor-core/ ADMIN_PASSWORD_FILE="$D/admin" \
    PROJECTS_FILE="$D/projects" ROBOTS_FILE="$D/robots.txt" ROBOT_SECRETS_DIR="$D/robots" WORK="$D/work" \
    WAIT_SECONDS=5 RETRY_SECONDS=0
  printf '{"status":"healthy","components":[{"name":"core","status":"healthy"},{"name":"registry","status":"healthy"}]}' >"$D/stub/healthy.json"
  printf '{"status":"unhealthy","components":[{"name":"core","status":"healthy"},{"name":"registry","status":"unhealthy"}]}' >"$D/stub/unhealthy.json"
  printf '[]' >"$D/stub/none.json"
  printf '{"id":7,"name":"robot$customer-a","secret":"generated","creation_time":"2026-12-31T00:00:00Z","expires_at":-1}' >"$D/stub/created.json"
  printf '[{"creation_time":"2026-12-31T00:00:00Z","description":"x","disable":false,"duration":-1,"editable":true,"expires_at":-1,"id":3,"level":"system","name":"robot$other-customer-a","permissions":[]},{"creation_time":"2026-12-31T00:00:00Z","description":"x","disable":false,"duration":-1,"editable":true,"expires_at":-1,"id":7,"level":"system","name":"robot$customer-a","permissions":[{"access":[{"action":"pull","resource":"repository"}],"kind":"project","namespace":"products"}]}]' >"$D/stub/found.json"
}
route() { echo "$*" >>"$STUB_DIR/routes"; }
healthy() {
  route GET /ping 200
  route GET /health 200 healthy.json
}
calls() { grep -v -E '^GET /(ping|health) ' "$STUB_DIR/log" || true; }
# nocall <regex>: no call matched it (bats does not fail on a negated command).
nocall() { if calls | grep -qE -- "$1"; then echo "unexpected call: $(calls | grep -E -- "$1")"; return 1; fi; }
# absent <text> <file>
absent() { if grep -qF -- "$1" "$2"; then echo "$1 is in $2"; return 1; fi; }

@test "waits while Harbor does not answer or reports a part unhealthy, then goes on" {
  route once GET /ping 000
  route once GET /ping 200
  route once GET /health 200 unhealthy.json
  healthy
  run bash "$S"
  assert_success
  assert_output --partial "Harbor at http://harbor-core is healthy"
  [ "$(grep -c '^GET /ping' "$STUB_DIR/log")" = 3 ]
}

@test "fails when Harbor is not healthy within WAIT_SECONDS, saying so" {
  route GET /ping 200
  route GET /health 200 unhealthy.json
  WAIT_SECONDS=0 run bash "$S"
  assert_failure
  assert_output --partial "was not healthy within 0s"
}

@test "a missing project is created with its visibility" {
  healthy
  printf 'products false\npublic-docs true\n' >"$PROJECTS_FILE"
  route POST /projects 201
  run bash "$S"
  assert_success
  assert_output --partial "project products created (public: false)"
  calls | grep -qxF 'POST /projects {"project_name":"products","metadata":{"public":"false"}}'
  calls | grep -qxF 'POST /projects {"project_name":"public-docs","metadata":{"public":"true"}}'
}

@test "a project that is there gets its visibility set, and is not created again" {
  healthy
  printf 'products false\n' >"$PROJECTS_FILE"
  route HEAD '/projects?project_name=products' 200
  route PUT /projects/products 200
  run bash "$S"
  assert_success
  nocall '^POST /projects'
  calls | grep -qxF 'PUT /projects/products {"metadata":{"public":"false"}}'
}

@test "a project created meanwhile (409) is not an error" {
  healthy
  printf 'products false\n' >"$PROJECTS_FILE"
  route POST /projects 409
  run bash "$S"
  assert_success
  assert_output --partial "project products already there"
}

@test "a project Harbor refuses fails the run" {
  healthy
  printf 'products false\n' >"$PROJECTS_FILE"
  route POST /projects 500
  run bash "$S"
  assert_failure
  assert_output --partial "creating project products: HTTP 500"
}

@test "a project name Harbor would refuse, or a visibility that is not true or false, fails before any call" {
  healthy
  printf 'Products false\n' >"$PROJECTS_FILE"
  run bash "$S"
  assert_failure
  assert_output --partial "project name 'Products'"
  printf 'products yes\n' >"$PROJECTS_FILE"
  run bash "$S"
  assert_failure
  assert_output --partial "public must be true or false"
  nocall '^POST'
}

@test "a missing robot is created, system level, never expiring, pull-only on its projects, then given its Secret's secret" {
  healthy
  printf 'customer-a products,base repository:pull\n' >"$ROBOTS_FILE"
  route GET '/robots?q=name%3Dcustomer-a&page_size=10' 200 none.json
  route POST /robots 201 created.json
  route PATCH /robots/7 200
  run bash "$S"
  assert_success
  assert_output --partial 'robot robot$customer-a created'
  calls | grep -qxF 'POST /robots {"name":"customer-a","description":"harbor-config bootstrap","level":"system","duration":-1,"disable":false,"permissions":[{"kind":"project","namespace":"products","access":[{"resource":"repository","action":"pull"}]},{"kind":"project","namespace":"base","access":[{"resource":"repository","action":"pull"}]}]}'
  calls | grep -qxF 'PATCH /robots/7 {"secret":"Pull-Secret-1"}'
}

@test "a robot that is there (picked by its exact name) gets its permissions and its secret set, and is not created again" {
  healthy
  printf 'customer-a products repository:pull,artifact:read\n' >"$ROBOTS_FILE"
  route GET '/robots?q=name%3Dcustomer-a&page_size=10' 200 found.json
  route PUT /robots/7 200
  route PATCH /robots/7 200
  run bash "$S"
  assert_success
  nocall '^POST /robots'
  nocall '/robots/3'
  calls | grep -qxF 'PUT /robots/7 {"id":7,"name":"robot$customer-a","description":"harbor-config bootstrap","level":"system","duration":-1,"disable":false,"permissions":[{"kind":"project","namespace":"products","access":[{"resource":"repository","action":"pull"},{"resource":"artifact","action":"read"}]}]}'
  calls | grep -qxF 'PATCH /robots/7 {"secret":"Pull-Secret-1"}'
}

@test "a second run against what the first left makes only the same updates (idempotent)" {
  healthy
  printf 'products false\n' >"$PROJECTS_FILE"
  printf 'customer-a products repository:pull\n' >"$ROBOTS_FILE"
  route HEAD '/projects?project_name=products' 200
  route PUT /projects/products 200
  route GET '/robots?q=name%3Dcustomer-a&page_size=10' 200 found.json
  route PUT /robots/7 200
  route PATCH /robots/7 200
  run bash "$S"
  assert_success
  first=$(calls)
  : >"$STUB_DIR/log"
  run bash "$S"
  assert_success
  [ "$(calls)" = "$first" ]
  nocall '^POST'
}

@test "a robot with no secret in its Secret fails, and none is created" {
  healthy
  printf 'customer-b products repository:pull\n' >"$ROBOTS_FILE"
  run bash "$S"
  assert_failure
  assert_output --partial "robot customer-b: no secret at"
  nocall '^POST /robots'
}

@test "a secret Harbor refuses (too weak) fails the run" {
  healthy
  printf 'customer-a products repository:pull\n' >"$ROBOTS_FILE"
  route GET '/robots?q=name%3Dcustomer-a&page_size=10' 200 none.json
  route POST /robots 201 created.json
  route PATCH /robots/7 400
  run bash "$S"
  assert_failure
  assert_output --partial 'setting robot robot$customer-a'"'"'s secret: HTTP 400'
}

@test "an access that is not resource:action fails" {
  healthy
  printf 'customer-a products pull\n' >"$ROBOTS_FILE"
  route GET '/robots?q=name%3Dcustomer-a&page_size=10' 200 none.json
  run bash "$S"
  assert_failure
  assert_output --partial "robot access 'pull' is not resource:action"
}

@test "the admin password and the robot's secret are never on curl's command line" {
  healthy
  printf 'customer-a products repository:pull\n' >"$ROBOTS_FILE"
  route GET '/robots?q=name%3Dcustomer-a&page_size=10' 200 none.json
  route POST /robots 201 created.json
  route PATCH /robots/7 200
  run bash "$S"
  assert_success
  absent Adm1n "$STUB_DIR/argv"
  absent Pull-Secret "$STUB_DIR/argv"
  grep -qF 'user = "admin:Adm1n-pass\"word"' "$WORK/curl.cfg"
  [ ! -e "$WORK/body.json" ]
}

@test "no admin password fails at once" {
  : >"$ADMIN_PASSWORD_FILE"
  run bash "$S"
  assert_failure
  assert_output --partial "no admin password"
}
