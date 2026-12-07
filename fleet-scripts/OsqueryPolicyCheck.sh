#!/bin/zsh
#
# osquery_policy_check.sh -- run osquery policy queries and report the result.
# Target: macOS 11+, executed by Fleet as root under /bin/zsh.
#
# Fleet policy semantics are reproduced here: a query PASSES if it returns one
# or more rows and FAILS if it returns none. Crucially, a query that ERRORS
# (missing table, bad SQL, missing permission) also returns zero rows -- so an
# error is reported separately rather than being counted as a clean failure.
# That distinction is the whole point of this script; in the Fleet UI an errored
# policy silently drops the host from the results instead of showing red.
#
# RUNNING ALONGSIDE fleetd
#   fleetd already has an osqueryd holding the RocksDB lock, so a second
#   instance must not touch it. Queries run with:
#     --ephemeral --disable_database --disable_extensions
#   Without these the shell either blocks on the pidfile or refuses to start.
#
# USAGE
#   sudo ./osquery_policy_check.sh                run the built-in policies
#   sudo ./osquery_policy_check.sh --query "SQL"  run one ad-hoc query
#   sudo ./osquery_policy_check.sh --verbose      show the SQL and raw output
#   sudo ./osquery_policy_check.sh --strict       exit 1 if anything fails
#
# EXIT CODES
#   0  normal (default even with failures; Fleet marks non-zero as a failed run)
#   1  failures present, only with --strict
#   2  osquery not found or unusable
#
# ADDING POLICIES
#   Append a line to the policies() heredoc: NAME|||SQL
#   Keep the SQL on one line. Do not use the pipe character inside the SQL.

if [ -n "${ZSH_VERSION:-}" ]; then
    emulate -R sh 2>/dev/null || :
fi
PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin
export PATH

set -u

VERSION="1.0.0"
VERBOSE=0
STRICT=0
ADHOC=""
OSQ=""
OSQ_FLAGS="--json --ephemeral --disable_database --disable_extensions"

if [ -t 1 ] && [ "$(tput colors 2>/dev/null || echo 0)" -ge 8 ]; then
    B=$'\033[1m'; DIM=$'\033[2m'; R=$'\033[0m'
    RED=$'\033[38;5;203m'; GRN=$'\033[38;5;114m'; YLW=$'\033[38;5;221m'
    CYN=$'\033[38;5;80m';  GRY=$'\033[38;5;245m'
else
    B=""; DIM=""; R=""; RED=""; GRN=""; YLW=""; CYN=""; GRY=""
fi

hr() { printf "${GRY}%s${R}\n" "$(printf '%.0s-' $(seq 1 "${1:-76}"))"; }
die() { printf "\n  ${RED}x${R} %s\n\n" "$1" >&2; exit 2; }

# ---------------------------------------------------------------------------
# policies -- NAME|||SQL, one per line
# ---------------------------------------------------------------------------

policies() {
cat <<'POLICY_EOF'
Find My Mac enabled|||SELECT 1 WHERE EXISTS (SELECT 1 FROM nvram WHERE name = 'fmm-mobileme-token-FMM' AND value != '') OR EXISTS (SELECT 1 FROM plist WHERE path = '/Library/Preferences/com.apple.FindMyMac.plist' AND key = 'FMMEnabled' AND value IN ('1','true'));
POLICY_EOF
}

# ---------------------------------------------------------------------------
# locate osquery
# ---------------------------------------------------------------------------

find_osquery() {
    # Explicit override wins.
    if [ -n "${OSQUERY_BIN:-}" ] && [ -x "${OSQUERY_BIN}" ]; then
        OSQ=$OSQUERY_BIN; return 0
    fi
    # Standalone osquery package, then Homebrew, then PATH.
    for c in \
        /opt/osquery/lib/osquery.app/Contents/MacOS/osqueryd \
        /usr/local/bin/osqueryi \
        /opt/homebrew/bin/osqueryi \
        /usr/local/osquery/bin/osqueryd
    do
        [ -x "$c" ] && { OSQ=$c; return 0; }
    done
    c=$(command -v osqueryi 2>/dev/null) && [ -n "$c" ] && { OSQ=$c; return 0; }
    # fleetd ships osqueryd under a versioned path inside /opt/orbit.
    c=$(find /opt/orbit -type f -name osqueryd -perm -u+x 2>/dev/null | head -1)
    [ -n "$c" ] && { OSQ=$c; return 0; }
    return 1
}

# Shell mode: osqueryi implies it, osqueryd needs -S.
osq_run() {
    case ${OSQ##*/} in
        osqueryd) "$OSQ" -S $OSQ_FLAGS "$1" 2>"$ERRF" ;;
        *)        "$OSQ"    $OSQ_FLAGS "$1" 2>"$ERRF" ;;
    esac
}

# ---------------------------------------------------------------------------

while [ $# -gt 0 ]; do
    case $1 in
        --verbose|-v) VERBOSE=1 ;;
        --strict)     STRICT=1 ;;
        --query)      shift; ADHOC=${1:-} ;;
        -h|--help)    sed -n '3,30p' "$0" | sed 's/^#\{0,1\} \{0,1\}//'; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
    shift
done

[ "$(id -u)" -eq 0 ] || printf "  ${YLW}!${R} not running as root; nvram and some plists will be unreadable\n" >&2

find_osquery || die "no osquery binary found (set OSQUERY_BIN=/path/to/osqueryd)"

TMP=$(mktemp -d /tmp/osqcheck.XXXXXXXX) || die "cannot create temp dir"
chmod 700 "$TMP"
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
ERRF="$TMP/err"; ROWS="$TMP/rows"

printf '\n'
printf "  ${CYN}${B}osquery-policy-check${R}  ${DIM}v%s${R}\n" "$VERSION"
printf "  ${DIM}%s -- %s${R}\n" "$(uname -n 2>/dev/null)" "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
printf "  ${DIM}osquery: %s${R}\n\n" "$OSQ"

: > "$ROWS"
PASS=0; FAIL=0; ERR=0

run_one() {
    _name=$1; _sql=$2
    _out=$(osq_run "$_sql")
    _err=$(cat "$ERRF" 2>/dev/null)

    # An errored query also yields an empty result set, so stderr is what
    # separates "not compliant" from "this check never actually ran".
    if [ -n "$_err" ]; then
        _state=ERROR; ERR=$((ERR + 1))
        _detail=$(printf '%s' "$_err" | head -1)
    else
        case $_out in
            *"{"*) _state=PASS; PASS=$((PASS + 1)); _detail="1 or more rows" ;;
            *)     _state=FAIL; FAIL=$((FAIL + 1)); _detail="0 rows" ;;
        esac
    fi

    printf '%s|||%s|||%s\n' "$_state" "$_name" "$_detail" >> "$ROWS"

    if [ "$VERBOSE" -eq 1 ]; then
        printf "  ${DIM}--- %s${R}\n" "$_name"
        printf "  ${GRY}%s${R}\n" "$_sql"
        printf "  ${GRY}%s${R}\n\n" "$(printf '%s' "$_out" | tr -d '\n' | cut -c1-200)"
    fi
}

if [ -n "$ADHOC" ]; then
    run_one "ad-hoc query" "$ADHOC"
else
    policies | while IFS= read -r line; do
        [ -n "$line" ] || continue
        case $line in \#*) continue ;; esac
        printf '%s\n' "$line"
    done > "$TMP/plist_in"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        pname=${line%%|||*}
        psql=${line#*|||}
        run_one "$pname" "$psql"
    done < "$TMP/plist_in"
fi

# ---------------------------------------------------------------------------
# report
# ---------------------------------------------------------------------------

WN=6
while IFS= read -r line; do
    n=${line#*|||}; n=${n%%|||*}
    [ ${#n} -gt $WN ] && WN=${#n}
done < "$ROWS"

printf "  ${B}%-7s %-${WN}s  %s${R}\n" "RESULT" "POLICY" "DETAIL"
hr $(( 7 + WN + 26 ))

while IFS= read -r line; do
    st=${line%%|||*}
    rest=${line#*|||}
    nm=${rest%%|||*}
    dt=${rest#*|||}
    case $st in
        PASS)  badge="${GRN}* PASS${R} " ;;
        FAIL)  badge="${RED}* FAIL${R} " ;;
        ERROR) badge="${YLW}* ERR ${R} " ;;
    esac
    printf "  %b %-${WN}s  ${DIM}%s${R}\n" "$badge" "$nm" "$dt"
done < "$ROWS"

printf '\n'
printf "  ${DIM}passed${R}  %s\n" "$PASS"
printf "  ${DIM}failed${R}  %s\n" "$FAIL"
[ "$ERR" -gt 0 ] && printf "  ${DIM}errors${R}  ${YLW}%s${R}\n" "$ERR"
printf '\n'

if [ "$ERR" -gt 0 ]; then
    printf "  ${YLW}!${R} ${YLW}%s check(s) could not run. These are NOT failures -- the query\n" "$ERR"
    printf "    never executed, so the result is unknown. Common causes: the table\n"
    printf "    does not exist in this osquery build, or fleetd lacks Full Disk\n"
    printf "    Access for the path being read.${R}\n\n"
fi

if [ "$FAIL" -gt 0 ]; then
    printf "  ${RED}${B}FINDINGS: %s policy failure(s)${R}\n\n" "$FAIL"
fi
if [ "$FAIL" -eq 0 ] && [ "$ERR" -eq 0 ]; then
    printf "  ${GRN}${B}All policies passed.${R}\n\n"
fi

if [ "$STRICT" -eq 1 ] && { [ "$FAIL" -gt 0 ] || [ "$ERR" -gt 0 ]; }; then
    exit 1
fi
exit 0
