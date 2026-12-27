#!/usr/bin/env bash
# Harbor's five images share one functional test: see that test.
exec "$(dirname "$0")/../../harbor-core/functional/test.sh"
