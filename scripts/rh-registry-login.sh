#!/usr/bin/env bash
# Log in to Red Hat's partner registry for one component:
#   RH_PYXIS_TOKEN=... scripts/rh-registry-login.sh <component-id>
#
# The username and password are the component's, as Red Hat's API gives them
# for the shared API key (ADR-002 rev 21). Until 2026-12-16 the API did not
# return them, and each component's key was stored by hand in an environment
# of its own; on that day the registry refused every stored key (SA-10394).
# Reading them at each login means a credential Red Hat changes is followed.
#
# Fails, and never skips: a component with an ID must reach Red Hat.
#
# The API key goes to curl, and the password to the container engine, on
# stdin. Neither is printed; on GitHub the password is masked as well.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
REGISTRY=${RH_REGISTRY_HOST:-quay.io}
BASE=${PYXIS_URL:-https://catalog.redhat.com/api/containers/v1}

die() {
  echo "rh-registry-login: $*" >&2
  exit 1
}

ID=${1:?usage: rh-registry-login.sh <component-id>}
[[ "$ID" =~ ^[a-f0-9]{24}$ ]] || die "'$ID' is not a Partner Connect component ID (24 hex characters)"
: "${RH_PYXIS_TOKEN:?RH_PYXIS_TOKEN must be set (from a repository secret)}"
KEY=$(printf '%s' "$RH_PYXIS_TOKEN" | tr -d '[:space:]')

# The answer holds the password: a private file, removed on exit.
umask 077
body=$(mktemp)
trap 'rm -f "$body"' EXIT
code=$(printf 'header = "X-API-KEY: %s"\n' "$KEY" |
  curl --config - -s --max-time 30 -o "$body" -w '%{http_code}' "$BASE/projects/certification/id/$ID/secrets" || true)
[ "$code" = 200 ] || die "Red Hat's API answered HTTP ${code:-none} for the registry credentials of component $ID"
username=$(jq -r '.registry_credentials.username // ""' "$body" 2>/dev/null) || username=""
password=$(jq -r '.registry_credentials.password // ""' "$body" 2>/dev/null) || password=""
[ -z "$password" ] || [ -z "${GITHUB_ACTIONS:-}" ] || echo "::add-mask::$password"
if [ -z "$username" ] || [ -z "$password" ]; then
  die "Red Hat's API has no registry credentials for component $ID (Partner Connect → the component → its registry login)"
fi
# A push goes to the component's own repository; its credentials name it.
[[ "$username" == *"$ID"* ]] || die "Red Hat's API gave credentials of another component for $ID. Not used."

if ! printf '%s' "$password" | "$ENGINE" login "$REGISTRY" -u "$username" --password-stdin >/dev/null 2>&1; then
  die "$REGISTRY refused the login for $username, with the credentials Red Hat's API gives"
fi
echo "rh-registry-login: logged in to $REGISTRY as $username" >&2
