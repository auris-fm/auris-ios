#!/bin/bash
# The lint gate that the TestFlight beta upload's archive build runs through the
# app target's strict SwiftLint build phase (`make lint`). It used to run ONLY
# in the beta-upload step, which executes on main alone: a violation could land
# on main through an all-green PR build and break the beta lane unseen
# (Buildkite 330, `empty_count` in CloudRouteSinkTests.swift). This step runs
# the same command with the same config on EVERY build — PR branches included —
# before the tests start, so the violation fails the build that introduced it.
set -euo pipefail
cd "$(dirname "$0")/../.."

echo "--- :swiftlint: make lint (same gate as the beta archive)"
# The BuildTools plugin needs the macOS SDK at resolution time and network
# access to fetch the pinned SwiftLintPlugins release on a cold cache.
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
(cd BuildTools && swift package resolve)
make lint
echo "Lint gate passed."
