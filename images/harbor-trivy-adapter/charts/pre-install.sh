#!/usr/bin/env bash
# What charts/harbor needs before it installs, for the chart test (story C.4):
# PostgreSQL, Valkey and an S3 store in the namespace, shared by the five
# Harbor images (charts/harbor/tests/chart-test/fixtures.sh).
exec "$(dirname "$0")/../../../charts/harbor/tests/chart-test/fixtures.sh"
