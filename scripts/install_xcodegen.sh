#!/bin/bash
# Puts the pinned XcodeGen on a GitHub runner's PATH. Homebrew has no ready-made build for the Intel
# runners, and compiling it took 7 to 10 of the test job's 25 minutes.
set -euo pipefail

version="2.49.1"
sha256="85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b"
archive="${RUNNER_TEMP}/xcodegen.zip"

curl --fail --silent --show-error --location --retry 3 --output "${archive}" \
  "https://github.com/yonaskolb/XcodeGen/releases/download/${version}/xcodegen.zip"
echo "${sha256}  ${archive}" | shasum -a 256 --check -
unzip -q "${archive}" -d "${RUNNER_TEMP}"
"${RUNNER_TEMP}/xcodegen/bin/xcodegen" --version
echo "${RUNNER_TEMP}/xcodegen/bin" >> "${GITHUB_PATH}"
