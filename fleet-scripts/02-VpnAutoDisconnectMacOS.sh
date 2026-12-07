#!/bin/zsh
# Upload this to Fleet (Controls > Scripts) and run it on macOS hosts (runs as root).

URL="$FLEET_SECRET_WG_GUARD_URL"          # raw gist URL, pinned to a revision
SHA256="$FLEET_SECRET_WG_GUARD_SHA256"    # SHA-256 of that exact file

# Refuse to run if a value is missing or was not substituted by Fleet
case "$URL" in
  https://*) ;;
  *) echo "[bootstrap] ERROR: WG_GUARD_URL secret is missing or invalid"; exit 1 ;;
esac
if ! printf '%s' "$SHA256" | grep -Eq '^[0-9a-f]{64}$'; then
  echo "[bootstrap] ERROR: WG_GUARD_SHA256 secret is missing or not a SHA-256 value"; exit 1
fi

tmp=$(mktemp /tmp/wg-guard-install.XXXXXX) || { echo "ERROR: mktemp failed"; exit 1; }
trap 'rm -f "$tmp"' EXIT

echo "[bootstrap] Downloading installer"
if ! curl -fsSL --retry 3 --max-time 120 -o "$tmp" "$URL"; then
  echo "[bootstrap] ERROR: download failed"; exit 1
fi

got=$(shasum -a 256 "$tmp" | awk '{ print $1 }')
if [ "$got" != "$SHA256" ]; then
  echo "[bootstrap] ERROR: checksum mismatch, refusing to run"
  echo "[bootstrap]   downloaded file SHA-256: $got"
  exit 1
fi
echo "[bootstrap] Checksum OK"

# Run it with the interpreter named on its first line (#!/bin/zsh, #!/bin/bash or #!/bin/sh)
interp=$(head -n1 "$tmp" | sed -n 's/^#![[:space:]]*//p' | awk '{ print $1 }')
case "$interp" in
  /bin/zsh|/bin/bash|/bin/sh) ;;
  *) echo "[bootstrap] ERROR: unexpected interpreter '$interp'"; exit 1 ;;
esac

echo "[bootstrap] Running installer with $interp"
"$interp" "$tmp"
rc=$?
echo "[bootstrap] Installer finished with exit code $rc"
exit "$rc"
