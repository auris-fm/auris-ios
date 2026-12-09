#!/bin/bash
# Run the device-only test plan on a PHYSICAL iOS device.
#
# The simulator test plan skips everything that starts real output hardware,
# because a stalled simulator audio server aborts the whole runner (see the
# skip reasons in .buildkite/lib/check-test-coverage.py). These tests still
# carry coverage — they run HERE, against a device, with this plan:
#
#   scripts/run-device-tests.sh <DEVICE_UDID>
#
# <DEVICE_UDID> is the UDID of the connected device
# (`xcrun devicectl list devices`, or `xcrun xctrace list devices`). The plan
# runs exactly the tests the simulator plan skips:
#
#   TapTimestampMappingProbe, SampleTimeOriginProbe, ExplicitScheduleOriginProbe,
#   FeederEffectsEndToEndTests (2 real-clock tests),
#   HandoffAdmissionOrderTests (2 real-clock tests)
#
# Example:
#   xcrun devicectl list devices
#   scripts/run-device-tests.sh 00008101-001A2B3C4D5E0031
set -euo pipefail

if [ $# -ne 1 ]; then
  echo "usage: $0 <DEVICE_UDID>   (find it with: xcrun devicectl list devices)" >&2
  exit 2
fi

DEVICE_UDID="$1"

cd "$(dirname "$0")/.."

xcodebuild test \
  -project podcasts.xcodeproj \
  -scheme pocketcasts \
  -testPlan DeviceTests \
  -destination "platform=iOS,id=$DEVICE_UDID"
