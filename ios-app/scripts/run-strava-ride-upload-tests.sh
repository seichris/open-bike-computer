#!/usr/bin/env bash
set -euo pipefail

DEV_SWIFT_COMPILER="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tools/development/swift_compile.py"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}/../.."
OUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/strava-ride-upload-tests.XXXXXX")"
trap 'rm -rf "$OUT_DIR"' EXIT
python3 "${DEV_SWIFT_COMPILER}" strava-ride-upload-1 -- \
  -swift-version 6 -strict-concurrency=complete \
  -default-isolation MainActor -D HOST_TESTING -parse-as-library \
  -o "${OUT_DIR}/tests"
"${OUT_DIR}/tests"
python3 "${DEV_SWIFT_COMPILER}" strava-ride-upload-client-1 -- \
  -D HOST_TESTING -parse-as-library \
  -o "${OUT_DIR}/client-tests"
"${OUT_DIR}/client-tests"

# Run the same service with Bicino Dev's upload permissions as well.
python3 "${DEV_SWIFT_COMPILER}" strava-ride-upload-client-1 -- \
  -D HOST_TESTING -D DEBUG -parse-as-library \
  -o "${OUT_DIR}/client-tests-dev"
"${OUT_DIR}/client-tests-dev"
