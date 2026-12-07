# Rubico FleetDM GitOps

![Fleet](https://img.shields.io/badge/Fleet-MDM-3DB67B)
![Docker](https://img.shields.io/badge/Docker-Compose-2496ED?logo=docker&logoColor=white)
![Ubuntu](https://img.shields.io/badge/Ubuntu-host-E95420?logo=ubuntu&logoColor=white)
![arm64](https://img.shields.io/badge/arch-arm64-0091BD?logo=arm&logoColor=white)

GitOps for the two Fleet (fleetdm) servers on one EC2 host (arm64):

| Region | Directory | Container | Host port | Memory (limit / swap) |
|---|---|---|---|---|
| India | `fdm.rubico.dev/` | `fleet` | `127.0.0.1:9443` | 900m / 2g |
| US | `fdmus.rubico.dev/` | `fleetus` | `127.0.0.1:9444` | 500m / 1500m |

A reverse proxy on the host terminates each public hostname and forwards to
the loopback port.

On the host this repo is cloned to `/home/fleet/release/app/`, so
`/home/fleet` itself stays clean. **Code and state are separate:**

- **Repo** (`/home/fleet/release/app/`): compose files, scripts, policies.
- **State** (`/home/fleet/release/app/fdm.rubico.dev`, `/home/fleet/release/app/fdmus.rubico.dev`):
  each region's `fleet.config`, `certificates/` and `data/`. They stay where
  they are, are never in git, and are referenced from the compose files via
  `STATE_DIR`, which `tools/deploy.sh` sets to `<parent of repo>/<region>`
  (override for testing: `STATE_DIR=/other/path tools/deploy.sh ...`).

- **Secrets**: only in each region's `fleet.config` in its state directory on
  the host. `.env.india` / `.env.us` hold names, ports, image tag and memory limits only.
- **Database/cache**: external MySQL and Redis, configured in each region's
  `fleet.config`. Take a database snapshot before any Fleet upgrade — Fleet
  migrations are one-way. (India's RDS has **no automated backups**.)
- **Image**: built on the host, not pulled from a registry. A bare
  `docker compose` inside a region directory no longer works — there is no
  `docker-compose.yml` there. Always use `tools/deploy.sh` (or `make`).

```bash
tools/deploy.sh fdm.rubico.dev ps
tools/deploy.sh fdmus.rubico.dev logs --tail 100 fleet
tools/deploy.sh fdmus.rubico.dev config      # render the merged config
```

Or with `make` (`team` is `india` or `us`, default `india`):

```bash
make ps team=us
make logs team=us
make config team=india
make up team=india          # dry-run, asks y/N, then up -d --wait
make build V=4.92.0         # build fleet:v4.92.0-<host arch>
```

## Deploying

Run the **Deploy Fleet** workflow (Actions → Run workflow) and pick a region.
It runs two jobs over SSH, in order:

1. **`migrate`** — updates the checkout to `origin/main`, checks the image tag
   from the region's env file (`.env.india` / `.env.us`) exists on the host, and runs `fleet prepare db`
   in a one-off container only if the tag changed. Refuses to run against a
   stack still on the old layout.
2. **`deploy`** (only if `migrate` succeeds) — `up -d --wait` (fails the job if
   the container isn't healthy), then prunes dangling image layers.

Needs a Gitea Actions runner on `git.rubico.tech` with the `ubuntu-latest`
label, and secrets `SSH_HOST`, `SSH_USERNAME`, `SSH_PRIVATE_KEY`. The SSH user
must be able to run `docker` without sudo (the `fleet` user can).

Gating migration behind its own job means `prepare db` only ever runs on an
intentional deploy — never as a side effect of a restart, reboot or OOM kill.

## Upgrading Fleet (one region at a time)

1. Read the target version's [release notes](https://github.com/fleetdm/fleet/releases)
   for migrations and breaking changes.
2. Snapshot the region's database.
3. On the host, build the image (heavy: Node heap is 3 GB on a host that also
   runs both Fleet containers — do it off-peak):
   ```bash
   cd /home/fleet/fleetdm && tools/build.sh 4.92.0     # -> fleet:v4.92.0-arm64
   ```
4. PR changing `FLEET_IMAGE` in `fdm.rubico.dev/.env.india`, merge to `main`, run
   the workflow for `fdm.rubico.dev`. Watch the `migrate` log for `prepare db`.
5. Confirm healthy and hosts checking in. Later, repeat for `fdmus.rubico.dev`.

A region on an older tag keeps working until you deploy it, so staged
upgrades need no extra tooling. Don't prune old images by hand until the
upgrade has soaked — the previous tag is your fast rollback.


## Building the image in CI (ECR)

The Fleet image is built by the **Build Fleet image (ECR)** workflow
([`.gitea/workflows/build-image.yml`](.gitea/workflows/build-image.yml)) on a
self-hosted Graviton runner (c6g.xlarge). It is a native arm64 build (no QEMU),
and the result is pushed to Amazon ECR. The Fleet host then pulls the image from
ECR, pinned by digest. `make build` / `tools/build.sh` still work as a local
fallback.

| Repo | Purpose | Tags |
|---|---|---|
| `fleet` | Images | Immutable. `v4.94.0-<sha7>` (unique per build) and `v4.94.0` (first build of that version) |
| `fleet-cache` | BuildKit layer cache | Mutable. A single `buildcache` tag, overwritten each build |

The cache is in its own repo because `--cache-to` overwrites `buildcache` on
every build, which an immutable repo would reject.

### Trigger a build

- **Manual:** Actions → *Build Fleet image (ECR)* → Run workflow, then set
  `fleet_tag` (e.g. `fleet-v4.95.0`).
- **Automatic:** any push to `main` that changes `build/Dockerfile.arm64`. This
  builds the Dockerfile's default `ARG FLEET_TAG`.

At the end, the log prints the digest and a line ready to paste:

```
FLEET_IMAGE=<acct>.dkr.ecr.<region>.amazonaws.com/fleet@sha256:<digest>
```

**How long it takes**
- **Cold build:** about 15–25 minutes on a c6g.xlarge (Go and the Node frontend build).
- **Same repo commit and Fleet version again:** the workflow finds the tag in
  ECR and skips the build, finishing in seconds.
- **Dockerfile edited, same Fleet version:** unchanged layers come from the ECR
  cache, so only the changed steps rebuild.
- **New Fleet version:** the Fleet source changes, so most layers rebuild. On a
  **persistent** runner the BuildKit cache mounts (Go build cache, Go modules,
  yarn) are kept in the `fleet-builder` container and speed this up. On an
  **ephemeral** runner those mounts are lost every run, and the registry cache
  holds layers only, so a new version is a cold build.

### Upgrade to a new Fleet version

1. Read the [release notes](https://github.com/fleetdm/fleet/releases).
2. Open a PR that changes both `ARG FLEET_TAG=` lines in `build/Dockerfile.arm64`,
   then merge it. The push builds the image. (Or run the workflow by hand.)
3. Open a PR that changes `FLEET_IMAGE` in `fdm.rubico.dev/.env.india` to the
   printed digest, keeping the version as a comment, then merge it:
   `FLEET_IMAGE=<acct>.dkr.ecr.<region>.amazonaws.com/fleet@sha256:<digest>   # v4.95.0-<sha7>`
4. Snapshot the India database. Migrations are one-way.
5. On the host, as `fleet`:
   ```bash
   cd /home/fleet/release/app && git pull --ff-only
   tools/ecr-deploy.sh fdm.rubico.dev --migrate
   ```
   The script pulls the image, runs `fleet prepare db`, starts the container,
   and waits for `/healthz` on that region's port. It prints a rollback command
   that includes the previous image.
6. Once India has been stable for a while, do the same for `fdmus.rubico.dev`
   with `.env.us`.

To roll back without editing git, run:
`FLEET_IMAGE='<previous image>' tools/ecr-deploy.sh fdm.rubico.dev`. This
can't undo migrations, so restore the snapshot first if `--migrate` ran.

> `deploy.yml` has not been converted to ECR yet. Use `tools/ecr-deploy.sh` for
> ECR images.

### One-time setup

**Placeholders:** in the files under `aws/`, replace `REGION` and `ACCOUNT_ID`:
```bash
sed -e 's/REGION/<region>/g' -e 's/ACCOUNT_ID/<account-id>/g' aws/iam-runner-ecr-push.json > /tmp/runner.json
sed -e 's/REGION/<region>/g' -e 's/ACCOUNT_ID/<account-id>/g' aws/iam-server-ecr-pull.json > /tmp/server.json
```

**Build runner (Graviton EC2)**
- Install Docker with the buildx plugin, AWS CLI v2, `git` and `curl`.
- Register `act_runner` to **this repository only**, not to the org or the whole
  instance, with label `linux-arm64:host`. If you use a different label, change
  `runs-on` in the workflow. Jobs run on the host and can use Docker, which is
  root-equivalent, so this VM should only be used for building.
- Attach an instance role with the runner policy:
  `aws iam put-role-policy --role-name <runner-role> --policy-name fleet-ecr-push --policy-document file:///tmp/runner.json`
- Require IMDSv2:
  `aws ec2 modify-instance-metadata-options --instance-id <id> --http-tokens required`
- Optional: set a Gitea variable `AWS_REGION`. If it's empty, the workflow reads
  the region from instance metadata.

The workflow creates both ECR repos if they're missing (scan on push, AES256
encryption) and applies the lifecycle policies on every run. To apply them by
hand:
```bash
aws ecr put-lifecycle-policy --repository-name fleet       --lifecycle-policy-text file://aws/ecr-lifecycle-policy.json
aws ecr put-lifecycle-policy --repository-name fleet-cache --lifecycle-policy-text file://aws/ecr-cache-lifecycle-policy.json
```
`fleet` keeps the 10 newest `v*` images and deletes untagged images after 7 days.
`fleet-cache` only deletes untagged manifests, so `buildcache` is never deleted.

**Fleet host (pull only)**
1. Attach an instance role with the pull policy, which can pull only the `fleet`
   repo and can't push:
   `aws iam put-role-policy --role-name <fleet-host-role> --policy-name fleet-ecr-pull --policy-document file:///tmp/server.json`
   AWS's managed `AmazonEC2ContainerRegistryReadOnly` policy also works, but it
   can read every repo in the account.
2. Install the credential helper and register it for the ECR registry only.
   Run this as the user that runs `docker` (`fleet`):
   ```bash
   sudo apt-get update && sudo apt-get install -y amazon-ecr-credential-helper
   mkdir -p ~/.docker && chmod 700 ~/.docker
   python3 - <<'EOF'
   import json, os, pathlib
   p = pathlib.Path.home() / ".docker/config.json"
   cfg = json.loads(p.read_text()) if p.exists() else {}
   reg = "<account-id>.dkr.ecr.<region>.amazonaws.com"
   cfg.setdefault("credHelpers", {})[reg] = "ecr-login"
   cfg.get("auths", {}).pop(reg, None)          # drop any stale `docker login` token
   p.write_text(json.dumps(cfg, indent=2)); os.chmod(p, 0o600)
   EOF
   docker pull <account-id>.dkr.ecr.<region>.amazonaws.com/fleet:v4.94.0   # test
   ```
   The helper gets a fresh token from the instance role on every pull, so the
   12-hour ECR token expiry never breaks a pull. No `docker login` is needed and
   no AWS keys are stored on disk.

## Editing `fleet.config` or certificates

Done directly in the region's state directory on the host (e.g.
`/home/fleet/release/app/fdm.rubico.dev/fleet.config`), outside this flow, then
`tools/deploy.sh <region> restart fleet` (or `make restart team=<india|us>`).
