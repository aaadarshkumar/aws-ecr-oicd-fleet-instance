#!/usr/bin/env bash
# Run docker compose for one region: tools/deploy.sh <region> <compose args...>
#   tools/deploy.sh fdm.rubico.dev ps
#   tools/deploy.sh fdmus.rubico.dev up -d
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
region="${1:?usage: deploy.sh <fdm.rubico.dev|fdmus.rubico.dev|fdm.root.co|fdmus.root.co> <compose args...>}"
shift
[ -f "$ROOT/$region/docker-compose.region.yml" ] || { echo "unknown region: $region" >&2; exit 1; }

# Each region has its own env file in its folder. It is passed with --env-file,
# so Compose loads exactly this file (a stray .env is never read).
# fdm.root.co / fdmus.root.co are the folder names used in the GitHub test repo.
case "$region" in
  fdm.rubico.dev|fdm.root.co)     envfile=.env.india ;;
  fdmus.rubico.dev|fdmus.root.co) envfile=.env.us ;;
  *) echo "no env file mapped for region: $region" >&2; exit 1 ;;
esac
[ -f "$ROOT/$region/$envfile" ] || { echo "missing $region/$envfile" >&2; exit 1; }

# State (fleet.config, certificates/, data/) lives in this region's folder inside
# the repo. It is gitignored, so it is never committed.
export STATE_DIR="${STATE_DIR:-$ROOT/$region}"

# Docker silently creates a missing bind-mount source as an empty root-owned
# DIRECTORY (fleet.config becomes a folder and Fleet cannot start).
# Refuse to create/start containers unless the real files exist.
case "${1:-}" in
  up|run|create|start|restart)
    [ -f "$STATE_DIR/fleet.config" ] || { echo "ERROR: $STATE_DIR/fleet.config is missing or not a regular file" >&2; exit 1; }
    [ -d "$STATE_DIR/certificates" ] || { echo "ERROR: $STATE_DIR/certificates is missing" >&2; exit 1; }
    ;;
esac

cd "$ROOT/$region"
exec docker compose \
  --env-file "$envfile" \
  -f ../docker-compose.base.yml \
  -f docker-compose.region.yml \
  --project-directory . "$@"
