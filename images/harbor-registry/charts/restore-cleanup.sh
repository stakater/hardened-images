#!/usr/bin/env bash
# Undo restore-pre-install.sh outside the namespace (charts/harbor-config/tests/chart-test/ha-cleanup.sh).
exec "$(dirname "$0")/../../../charts/harbor-config/tests/chart-test/ha-cleanup.sh"
