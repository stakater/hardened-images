#!/usr/bin/env bash
# Log in to Red Hat's partner registry for one component:
#   scripts/rh-registry-login.sh <component-id> [image-name]
#
# The username is derived from the component ID. The registry key comes from
# (ADR-002 rev 15, story P.2j):
#   RH_REGISTRY_KEY: this component's key alone, the secret of that name in
#     the GitHub environment rh-<image name>, which the calling job opens.
#     (Until 2026-12-09 one shared secret held every key; it is deleted.)
# Fetching the key from Red Hat's API with RH_PYXIS_TOKEN was tried and is not
# possible: the API does not return it (docs/setup.md, step 6c).
#
# Exit status:
#   0  logged in
#   3  no key is available for this component: the caller skips the Red Hat
#      stage and says so. This is a normal state for a new image.
#   1  anything else: a malformed secret, or the registry refused the login
#
# The key is passed to the container engine on stdin and is never printed.
set -euo pipefail

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
REGISTRY=${RH_REGISTRY_HOST:-quay.io}

ID=${1:?usage: rh-registry-login.sh <component-id> [image-name]}
IMAGE_NAME=${2:-}
[[ "$ID" =~ ^[a-f0-9]{24}$ ]] || {
  echo "rh-registry-login: '$ID' is not a Partner Connect component ID (24 hex characters)" >&2
  exit 1
}
# ⚠️ From Red Hat's push instructions, as remembered. The first real login confirms it.
USERNAME="redhat-isv-containers+$ID-robot"

key=${RH_REGISTRY_KEY:-}

if [ -z "$key" ]; then
  echo "rh-registry-login: no registry key for component $ID. Make the GitHub environment rh-${IMAGE_NAME:-<image name>}, limited to main, with the secret RH_REGISTRY_KEY holding this component's key (docs/setup.md, step 6b)." >&2
  exit 3
fi

# Mask it in GitHub's log, in case anything downstream echoes it.
[ -z "${GITHUB_ACTIONS:-}" ] || echo "::add-mask::$key"

if ! printf '%s' "$key" | "$ENGINE" login "$REGISTRY" -u "$USERNAME" --password-stdin >/dev/null 2>&1; then
  echo "rh-registry-login: $REGISTRY refused the login for $USERNAME. Check RH_REGISTRY_KEY in environment rh-${IMAGE_NAME:-<image name>}." >&2
  exit 1
fi
echo "rh-registry-login: logged in to $REGISTRY as $USERNAME" >&2
