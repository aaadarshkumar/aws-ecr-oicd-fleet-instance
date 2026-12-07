#!/usr/bin/env bash
# Build the arm64 Fleet image on this host: tools/build.sh 4.92.0
# Produces fleet:v<version>-arm64, the tag each region's .env points at.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ver="${1:?usage: build.sh <fleet version, e.g. 4.92.0>}"
# Context MUST be build/ — never $HOME (it holds fleet.config, certificates, data).
cd "$ROOT/build"
docker build \
  -f Dockerfile.arm64 \
  --build-arg FLEET_TAG="fleet-v${ver}" \
  -t "fleet:v${ver}-arm64" \
  .
