#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace: the
# plugin's deploy, whose cleanup this runs (scripts/smoke-test.sh runs this
# last; the namespace it deletes itself).
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)
"$(dirname "$0")/../../plugin-barman-cloud/smoke/cleanup.sh"
