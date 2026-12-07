#!/usr/bin/env bash
# Deploy the ECR image pinned (by digest) in a region's env file, then wait until Fleet is healthy.
#
#   tools/ecr-deploy.sh fdm.rubico.dev                 # deploy what .env.india pins
#   tools/ecr-deploy.sh fdm.rubico.dev --migrate       # new Fleet version: run DB migrations first
#   FLEET_IMAGE='<repo>@sha256:<digest>' tools/ecr-deploy.sh fdm.rubico.dev   # rollback / one-off, no git edit
#
# Re-running is safe: if the container already runs the target image, it only re-checks health.
# ECR auth: if ECR_TOKEN is set (the CI workflow passes one), it logs in just for the pull and always
# logs out again on exit. Without ECR_TOKEN, the existing docker login / credential helper is used.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

region="${1:?usage: ecr-deploy.sh <fdm.rubico.dev|fdmus.rubico.dev|fdm.root.co|fdmus.root.co> [--migrate]}"
shift
MIGRATE=false
for arg in "$@"; do
  case "$arg" in
    --migrate) MIGRATE=true ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

# fdm.root.co / fdmus.root.co are the folder names used in the GitHub test repo.
case "$region" in
  fdm.rubico.dev|fdm.root.co)     envfile="$region/.env.india" ;;
  fdmus.rubico.dev|fdmus.root.co) envfile="$region/.env.us" ;;
  *) echo "unknown region: $region" >&2; exit 2 ;;
esac
[ -f "$envfile" ] || { echo "missing $envfile" >&2; exit 1; }

# Read KEY=value from the env file without sourcing it (no code execution); drop inline comments/quotes.
envval() { sed -n "s/^$1=//p" "$envfile" | tail -1 | sed -e 's/[[:space:]]#.*$//' -e 's/[[:space:]]*$//' -e "s/^[\"']//" -e "s/[\"']$//"; }

OVERRIDE=false
if [ -n "${FLEET_IMAGE:-}" ]; then
  IMAGE="$FLEET_IMAGE"; OVERRIDE=true
else
  IMAGE="$(envval FLEET_IMAGE)"
fi
PORT="$(envval HOST_PORT)"

# Only digest-pinned ECR images, unless explicitly allowed (e.g. rolling back to the old local tag).
ECR_RE='^[0-9]{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com/[a-z0-9._/-]+@sha256:[0-9a-f]{64}$'
if ! [[ "$IMAGE" =~ $ECR_RE ]]; then
  if [ "${ALLOW_UNPINNED:-}" = "1" ]; then
    echo "WARNING: '$IMAGE' is not a digest-pinned ECR image (ALLOW_UNPINNED=1)."
  else
    echo "ERROR: FLEET_IMAGE must be <acct>.dkr.ecr.<region>.amazonaws.com/<repo>@sha256:<digest> (got '$IMAGE')." >&2
    echo "       Set ALLOW_UNPINNED=1 only to roll back to a non-ECR image." >&2
    exit 1
  fi
fi
[[ "$PORT" =~ ^[0-9]+$ ]] || { echo "HOST_PORT missing/invalid in $envfile" >&2; exit 1; }

CID="$(tools/deploy.sh "$region" ps -q fleet 2>/dev/null || true)"
PREV="none"
[ -n "$CID" ] && PREV="$(docker inspect -f '{{.Config.Image}}' "$CID")"

echo "Region : $region (port $PORT)"
echo "Running: $PREV"
echo "Target : $IMAGE$([ "$OVERRIDE" = true ] && echo '  (FLEET_IMAGE override)')"

health() {
  for i in $(seq 1 24); do
    if curl -fsS --max-time 5 "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1; then
      echo "Healthy: http://127.0.0.1:$PORT/healthz"
      return 0
    fi
    echo "[$i/24] waiting for /healthz ..."
    sleep 5
  done
  return 1
}

rollback_hint() {
  [ "$PREV" = "none" ] && return 0
  local extra=""
  [[ "$PREV" =~ $ECR_RE ]] || extra="ALLOW_UNPINNED=1 "
  echo
  echo "Roll back to the previous image with:"
  echo "  ${extra}FLEET_IMAGE='$PREV' tools/ecr-deploy.sh $region"
  echo "  (Rollback does not undo DB migrations. If --migrate ran, restore the DB snapshot first.)"
}

if [ "$PREV" = "$IMAGE" ]; then
  echo "Already running the target image. Checking health only."
  health && exit 0
  echo "ERROR: container runs the target image but is not healthy." >&2
  tools/deploy.sh "$region" logs --tail 50 fleet || true
  exit 1
fi

if [ -n "${ECR_TOKEN:-}" ]; then
  REGISTRY="${IMAGE%%/*}"
  trap 'docker logout "$REGISTRY" >/dev/null 2>&1 || true' EXIT   # never leave the token on disk
  printf '%s' "$ECR_TOKEN" | docker login --username AWS --password-stdin "$REGISTRY"
  unset ECR_TOKEN
fi

docker pull "$IMAGE"
export FLEET_IMAGE="$IMAGE"    # shell env wins over --env-file in docker compose

if [ "$MIGRATE" = true ]; then
  echo "Running DB migrations with $IMAGE (make sure a DB snapshot exists: migrations are one-way)..."
  tools/deploy.sh "$region" run --rm -T fleet /usr/bin/fleet prepare db --no-prompt -c /etc/fleet/fleet.config
fi

if tools/deploy.sh "$region" up -d --wait --wait-timeout 300 && health; then
  echo "Deployed $IMAGE to $region."
  [ "$OVERRIDE" = true ] && echo "NOTE: this used a FLEET_IMAGE override. Commit it to $envfile, or the next deploy reverts it."
  rollback_hint
  exit 0
fi

echo "ERROR: $region did not become healthy on $IMAGE." >&2
tools/deploy.sh "$region" logs --tail 80 fleet || true
rollback_hint
exit 1
