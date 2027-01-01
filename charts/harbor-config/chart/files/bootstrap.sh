#!/usr/bin/env bash
# harbor-config's bootstrap Job (story C.4 step 4): Harbor's projects and its
# robot accounts, through Harbor's API, from the chart's values. Idempotent: a
# second run with the same configuration changes nothing.
#
#   1. Waits (WAIT_SECONDS) until Harbor's core answers /api/v2.0/ping and
#      reports every part healthy, since this chart is installed before Harbor.
#   2. Each project of PROJECTS_FILE (lines "<name> <public: true|false>"):
#      created if missing, else its visibility set to the configured one.
#   3. Each robot of ROBOTS_FILE (lines "<name> <projects, comma-separated>
#      <access, comma-separated resource:action>"): a system robot that never
#      expires, created if missing, else its permissions set to the configured
#      ones; then its secret set to the one in ROBOT_SECRETS_DIR/<name>, a
#      Secret you own (secrets by reference: Harbor never chooses it, and a
#      second run sets the same one).
#
# The admin password is read from ADMIN_PASSWORD_FILE and given to curl in a
# config file, never on its command line. Every call that fails fails the run.
set -Eeuo pipefail

HARBOR_URL=${HARBOR_URL:?HARBOR_URL must be set}
HARBOR_URL=${HARBOR_URL%/}
ADMIN_USER=${ADMIN_USER:-admin}
ADMIN_PASSWORD_FILE=${ADMIN_PASSWORD_FILE:?ADMIN_PASSWORD_FILE must be set}
PROJECTS_FILE=${PROJECTS_FILE:?PROJECTS_FILE must be set}
ROBOTS_FILE=${ROBOTS_FILE:?ROBOTS_FILE must be set}
ROBOT_SECRETS_DIR=${ROBOT_SECRETS_DIR:-/robots}
WAIT_SECONDS=${WAIT_SECONDS:-1800}
RETRY_SECONDS=${RETRY_SECONDS:-5}
WORK=${WORK:-/tmp}
API="$HARBOR_URL/api/v2.0"

say() { echo "bootstrap: $*"; }
die() {
  echo "bootstrap: $*" >&2
  exit 1
}

[ -s "$ADMIN_PASSWORD_FILE" ] || die "no admin password at $ADMIN_PASSWORD_FILE"
cfg="$WORK/curl.cfg"
body="$WORK/body.json"
out="$WORK/out.json"
umask 077
# curl's config syntax: a quoted value, with \ and " escaped.
pw=$(sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' "$ADMIN_PASSWORD_FILE" | tr -d '\n')
printf 'user = "%s:%s"\n' "$ADMIN_USER" "$pw" >"$cfg"
unset pw

# api <method> <path> [<json body>]: prints the HTTP status; the reply is in $out.
api() {
  local data=()
  if [ -n "${3:-}" ]; then
    printf '%s' "$3" >"$body"
    data=(--data-binary "@$body")
  fi
  local code m=(-X "$1")
  # HEAD by -I: with -X HEAD curl waits for a body that never comes.
  [ "$1" != HEAD ] || m=(-I)
  code=$(curl -sS -K "$cfg" "${m[@]}" -H 'Content-Type: application/json' -H 'Accept: application/json' \
    -o "$out" -w '%{http_code}' --max-time 30 ${data[@]+"${data[@]}"} "$API$2") || code=000
  printf '%s' "${code:-000}"
}
reply() { cat "$out" 2>/dev/null || true; }

# 1. Harbor up: the core answers, and every part it reports is healthy.
deadline=$(($(date +%s) + WAIT_SECONDS))
until [ "$(api GET /ping)" = 200 ] && [ "$(api GET /health)" = 200 ] &&
  grep -q '"status":"healthy"' "$out" && ! grep -q '"status":"unhealthy"' "$out"; do
  [ "$(date +%s)" -lt "$deadline" ] || die "Harbor at $HARBOR_URL was not healthy within ${WAIT_SECONDS}s: $(reply | head -c 300)"
  sleep "$RETRY_SECONDS"
done
say "Harbor at $HARBOR_URL is healthy"

valid_name() { printf '%s' "$1" | grep -Eq '^[a-z0-9]([a-z0-9._-]*[a-z0-9])?$'; }

# 2. Projects.
while read -r name public _; do
  [ -n "${name:-}" ] || continue
  valid_name "$name" || die "project name '$name' is not one Harbor accepts"
  case "$public" in true | false) ;; *) die "project $name: public must be true or false, got '$public'" ;; esac
  code=$(api HEAD "/projects?project_name=$name")
  case "$code" in
    404)
      code=$(api POST /projects "{\"project_name\":\"$name\",\"metadata\":{\"public\":\"$public\"}}")
      case "$code" in
        201) say "project $name created (public: $public)" ;;
        409) say "project $name already there" ;;
        *) die "creating project $name: HTTP $code: $(reply | head -c 300)" ;;
      esac
      ;;
    200)
      code=$(api PUT "/projects/$name" "{\"metadata\":{\"public\":\"$public\"}}")
      [ "$code" = 200 ] || die "updating project $name: HTTP $code: $(reply | head -c 300)"
      say "project $name is there (public: $public)"
      ;;
    *) die "looking up project $name: HTTP $code: $(reply | head -c 300)" ;;
  esac
done <"$PROJECTS_FILE"

# permissions <projects> <access>: Harbor's permissions JSON, one entry per project.
permissions() {
  local projects=$1 access=$2 p a first=1 afirst json='['
  local IFS=,
  for p in $projects; do
    valid_name "$p" || die "robot project '$p' is not a project name Harbor accepts"
    [ "$first" = 1 ] || json="$json,"
    first=0
    json="$json{\"kind\":\"project\",\"namespace\":\"$p\",\"access\":["
    afirst=1
    for a in $access; do
      printf '%s' "$a" | grep -Eq '^[a-z-]+:[a-z-]+$' || die "robot access '$a' is not resource:action"
      [ "$afirst" = 1 ] || json="$json,"
      afirst=0
      json="$json{\"resource\":\"${a%%:*}\",\"action\":\"${a#*:}\"}"
    done
    json="$json]}"
  done
  printf '%s]' "$json"
}

# 3. Robots.
while read -r name projects access _; do
  [ -n "${name:-}" ] || continue
  valid_name "$name" || die "robot name '$name' is not one Harbor accepts"
  [ -n "${projects:-}" ] && [ -n "${access:-}" ] || die "robot $name: needs its projects and its access"
  secret_file="$ROBOT_SECRETS_DIR/$name"
  [ -s "$secret_file" ] || die "robot $name: no secret at $secret_file"
  perms=$(permissions "$projects" "$access")
  code=$(api GET "/robots?q=name%3D$name&page_size=10")
  [ "$code" = 200 ] || die "looking up robot $name: HTTP $code: $(reply | head -c 300)"
  # The robot whose name is exactly <prefix><name> (Harbor adds its prefix,
  # robot$ by default); its id is the only "id" in its object.
  obj=$(tr -d '\n' <"$out" | sed 's/},{"creation_time"/}\
{"creation_time"/g' | grep -E "\"name\":\"[^\"]*\\\$$name\"" | head -n 1 || true)
  if [ -z "$obj" ]; then
    code=$(api POST /robots "{\"name\":\"$name\",\"description\":\"harbor-config bootstrap\",\"level\":\"system\",\"duration\":-1,\"disable\":false,\"permissions\":$perms}")
    [ "$code" = 201 ] || die "creating robot $name: HTTP $code: $(reply | head -c 300)"
    id=$(tr -d '\n' <"$out" | sed -n 's/.*[{,]"id":\([0-9][0-9]*\).*/\1/p')
    full=$(tr -d '\n' <"$out" | sed -n 's/.*"name":"\([^"]*\)".*/\1/p')
    say "robot $full created"
  else
    id=$(printf '%s' "$obj" | sed -n 's/.*[{,]"id":\([0-9][0-9]*\).*/\1/p')
    full=$(printf '%s' "$obj" | sed -n 's/.*"name":"\([^"]*\)".*/\1/p')
    [ -n "$id" ] || die "robot $name: could not read its id"
    code=$(api PUT "/robots/$id" "{\"id\":$id,\"name\":\"$full\",\"description\":\"harbor-config bootstrap\",\"level\":\"system\",\"duration\":-1,\"disable\":false,\"permissions\":$perms}")
    [ "$code" = 200 ] || die "updating robot $full: HTTP $code: $(reply | head -c 300)"
    say "robot $full is there, its permissions set"
  fi
  [ -n "$id" ] || die "robot $name: Harbor returned no id"
  secret=$(tr -d '\n' <"$secret_file" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')
  code=$(api PATCH "/robots/$id" "{\"secret\":\"$secret\"}")
  unset secret
  rm -f "$body"
  [ "$code" = 200 ] || die "setting robot $full's secret: HTTP $code: $(reply | head -c 300)"
  say "robot $full: its secret is the one in its Secret"
done <"$ROBOTS_FILE"
say "done"
