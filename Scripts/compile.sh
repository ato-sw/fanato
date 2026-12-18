#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Emit only the binary directory on stdout for the packaging step.
build=(-c release --arch arm64 --scratch-path .build/package)
swift build "${build[@]}" >&2
swift build "${build[@]}" --show-bin-path
