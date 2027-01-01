#!/usr/bin/env bash
# Package a chart the factory writes and push it to GHCR by digest, with no tag:
#   scripts/publish-chart.sh charts/<name>
# stdout: <repository>@sha256:<digest>   (everything else goes to stderr)
#
# Story DS.6, docs/planning/ds6-chart-publishing.md. OUTWARD-FACING: only the
# workflow publish-charts.yaml runs it. The repository is
# $HARDENED_CHARTS/<name> (ADR-013: ghcr.io/stakater/hardened/charts/<name>);
# the release is the chart's own version (ADR-012 rule 40), which the caller
# tags with promote-image.sh only after sign-chart.sh (ADR-002 rule 3).
#
#   1. the chart must be publishable: source: stakater and a publish: block in
#      its ledger (a person's decision, ADR-012 rules 42, 43, 47), and
#      Chart.yaml's name the directory's (Helm names the repository after it);
#   2. its version must be free at the repository: a published version is
#      never pushed again (assert-tag-free.sh; a change needs a version bump);
#   3. helm package, then helm push to a registry of this run's own (Helm has
#      no push without a tag), crane pull of that digest as an OCI layout, and
#      crane push of the layout to <repository>@<digest>: by digest, with TLS,
#      no tag. --insecure is used only against the run's own registry;
#   4. the repository must then hold exactly that digest.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)

DIR=${1:?usage: publish-chart.sh charts/<name>}
DIR=${DIR%/}
NAME=$(basename "$DIR")
die() {
  echo "publish-chart: $NAME: $*" >&2
  exit 1
}
[[ "$DIR" =~ ^charts/[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "expected charts/<name>, got '$DIR'"
[ -f "$ROOT/$DIR/chart.yaml" ] || die "no ledger at $DIR/chart.yaml"
[ -f "$ROOT/$DIR/chart/Chart.yaml" ] || die "no chart at $DIR/chart"

ledger=$("$ROOT/scripts/yaml-to-json.sh" "$ROOT/$DIR/chart.yaml") || die "$DIR/chart.yaml does not parse"
chart=$("$ROOT/scripts/yaml-to-json.sh" "$ROOT/$DIR/chart/Chart.yaml") || die "$DIR/chart/Chart.yaml does not parse"
[ "$(jq -r '.source // ""' <<<"$ledger")" = stakater ] ||
  die "only a chart the factory writes (source: stakater) is published here; a wrapper is a follow-up (the plan's Out of scope)"
jq -e '.publish | type == "object"' <<<"$ledger" >/dev/null ||
  die "not publishable: its ledger has no publish: block (a person's decision, ADR-012 rules 42, 43, 47)"
[ "$(jq -r '.name // ""' <<<"$chart")" = "$NAME" ] ||
  die "Chart.yaml's name is '$(jq -r '.name // ""' <<<"$chart")', not the directory's: Helm would push it to another repository (ADR-013)"
VERSION=$(jq -r '.version // "" | tostring' <<<"$chart")
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?$ ]] || die "Chart.yaml's version '$VERSION' is not SemVer (rule 40)"
REPO="${HARDENED_CHARTS:-ghcr.io/stakater/hardened/charts}/$NAME"

# 2. A published version is never pushed again.
"$ROOT/scripts/assert-tag-free.sh" "$REPO" "$VERSION" >&2 ||
  die "$REPO:$VERSION is already published: a change to a published chart needs a new version (ADR-012 rule 40)"

# 3. Package, push to our own registry, copy by digest.
work="$ROOT/.ctx/publish-chart/$NAME.$$"
REG=$(run_name chart)
started=""
cleanup() {
  [ -z "$started" ] || stop_registry "$REG"
  rm -rf "$work" 2>/dev/null || true # the tool containers write as other users
}
trap cleanup EXIT
rm -rf "$work" && mkdir -p "$work/out" "$work/layout"
# The tool containers run as other users.
chmod -R a+rwx "$work"
"$ENGINE" run --rm -v "$ROOT/$DIR/chart:/c:ro" -v "$work/out:/out" "$HELM_IMAGE" package /c -d /out >&2 ||
  die "helm package failed"
tgz="$NAME-$VERSION.tgz"
[ -f "$work/out/$tgz" ] || die "helm package wrote no $tgz"

started=1
start_registry "$REG" >/dev/null || die "could not start a registry of this run's own"
pushed=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if pushed=$("$ENGINE" run --rm --network "$REG" -v "$work/out:/out:ro" "$HELM_IMAGE" \
    push "/out/$tgz" "oci://$REG:5000/stage" --plain-http 2>&1); then
    break
  fi
  pushed=""
  sleep 1
done
[ -n "$pushed" ] || die "helm push to the run's own registry failed"
local_ref="$REG:5000/stage/$NAME:$VERSION"
digest=$(REGISTRY_INSECURE=1 TOOL_NETWORK=$REG REGISTRY_AUTH_FILE=/nonexistent crane digest "$local_ref" | tail -n 1)
[[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] || die "could not read the digest Helm pushed (got '$digest')"
REGISTRY_INSECURE=1 TOOL_NETWORK=$REG REGISTRY_AUTH_FILE=/nonexistent CRANE_MOUNT="$work/layout:/l" \
  crane pull --format=oci "$REG:5000/stage/$NAME@$digest" /l >&2 || die "could not read the chart back as an OCI layout"
# The destination: TLS, the job's login, no tag.
CRANE_MOUNT="$work/layout:/l:ro" crane push /l "$REPO@$digest" >&2 || die "could not push $REPO@$digest"

# 4. Exactly that digest.
got=$(crane digest "$REPO@$digest" | tail -n 1) || die "pushed, but could not read $REPO@$digest back"
[ "$got" = "$digest" ] || die "the registry holds '$got', not the pushed $digest"
echo "publish-chart: pushed $REPO@$digest, version $VERSION, no tag yet" >&2
echo "$REPO@$digest"
