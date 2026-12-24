#!/usr/bin/env bash
# Exports the coverage of the last `swift test --enable-code-coverage` run as LCOV and prints it per folder.
#
#     swift test --enable-code-coverage [--parallel]
#     scripts/ci/coverage.sh [coverage.lcov]
#
# Only the app's own sources count: the tests, the build folder and the test bootstrap are left out.
#
# Fails when the total line coverage is below the minimum. The floor, 60 %, sits a couple of points under the 62.1 %
# measured in December 2026 without the integration servers (the lower of the two CI jobs), so it catches tests going
# missing, not noise. Raise it when the coverage goes up; ICLOUDY_COVERAGE_MINIMUM overrides it for one run.
set -euo pipefail
cd "$(dirname "$0")/../.."
output="${1:-coverage.lcov}"
minimum="${ICLOUDY_COVERAGE_MINIMUM:-60}"

bin="$(swift build --show-bin-path)"
profile="$bin/codecov/default.profdata"
bundle="$(ls -d "$bin"/*.xctest | head -1)"
executable="$bundle/Contents/MacOS/$(basename "$bundle" .xctest)"
if [[ ! -f "$profile" ]]; then echo "No coverage data at $profile: run swift test --enable-code-coverage first." >&2; exit 1; fi

xcrun llvm-cov export -format=lcov -instr-profile "$profile" "$executable" \
    -ignore-filename-regex='(/\.build/|/Tests/)' >"$output"
python3 scripts/ci/coverage_summary.py "$output" --minimum "$minimum"
