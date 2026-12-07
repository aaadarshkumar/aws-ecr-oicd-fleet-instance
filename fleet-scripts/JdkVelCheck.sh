#!/usr/bin/env bash
# java4shell-check.sh - find what needs updating on this Linux host for
# CVE-2026-114938 ("Java4Shell"), the OpenJDK HotSpot AVX-512 VBMI Base64 decoder bug.
#
# What it checks
#   1. CPU       can this machine trigger the bug at all? (needs avx512f, avx512bw, avx512vbmi, bmi2)
#   2. Running   every running JVM on the host and in containers: which service/container it is,
#                which Java it uses, whether that Java is affected, whether a stopgap flag is set,
#                and whether it needs a restart to pick up an update already installed on disk
#   3. On disk   Java runtimes installed but not running, including ones bundled inside products
#   4. Packages  Java packages from apt/dnf/yum/zypper/apk
# For every finding it prints the concrete fix (update package X, rebuild image Y, restart Z ...).
#
# Read-only: it changes nothing on the system.
#
# Usage:  sudo ./java4shell-check.sh [options]
#   --no-disk          skip the filesystem scan (running JVMs and packages only; much faster)
#   --paths "DIR ..."  limit the filesystem scan to these directories (default: /)
#   --attach           ask each running host JVM for its real version and flags via jcmd
#                      (most accurate; briefly attaches to the JVM; needs a JDK that has jcmd)
#   --csv FILE         also write the results as CSV (for collecting results from many servers)
#   --no-color         plain output
#   -h, --help         show this help
#
# Exit code: 0 nothing to do | 1 updates/restarts/checks needed |
#            2 at least one JVM is exploitable right now (affected Java + capable CPU + no stopgap) |
#            3 usage error
#
# Version thresholds come from the Oracle/OpenJDK advisories of 17 Nov 2026. Some distributions
# use their own version numbers or backport fixes; the script checks package changelogs for the
# CVE ID where it can, but confirm edge cases against your Java vendor's advisory.

set -u

CVE="CVE-2026-114938"
declare -A FIXED=([17]="17.0.21.1" [21]="21.0.13.1" [25]="25.0.5.1" [27]="27.0.1.1")
FIRST_AFFECTED_17="17.0.6"

DO_DISK=1
SCAN_PATHS=(/)
DO_ATTACH=0
CSV_FILE=""
USE_COLOR=1
EXIT=0

declare -a R_STATUS=() R_KIND=() R_LABEL=() R_SHORT=()
declare -A SEEN_HOME=() DISK_DONE=()
N_RUN=0 N_DISK=0 N_SKIPPED=0
HOST=$(hostname 2>/dev/null || cat /proc/sys/kernel/hostname)

# regex (matched against lower-cased cmdline + paths + unit + image)  ->  product name
PRODUCT_RULES=(
  'org\.logstash|/logstash/|logstash-core'                  'Elastic Logstash'
  'org\.opensearch|/opensearch/'                            'OpenSearch'
  'org\.elasticsearch|/elasticsearch/'                      'Elasticsearch'
  'keycloak'                                                'Keycloak'
  'confluence'                                              'Atlassian Confluence'
  'bitbucket'                                               'Atlassian Bitbucket'
  'bamboo'                                                  'Atlassian Bamboo'
  'atlassian.*crowd|/crowd/'                                'Atlassian Crowd'
  'jira|servicedesk'                                        'Atlassian Jira'
  'hudson\.remoting|(agent|slave|remoting)\.jar'            'Jenkins agent'
  'jenkins|hudson'                                          'Jenkins'
  'artifactory|jfrog'                                       'JFrog Artifactory'
  'gerrit'                                                  'Gerrit'
  'spinnaker'                                               'Spinnaker'
  'pingfederate|org\.pingidentity'                          'PingFederate'
  'papercut'                                                'PaperCut'
  'org\.apache\.zookeeper\.server'                          'Apache ZooKeeper'
  'connectdistributed|connectstandalone'                    'Kafka Connect'
  'kafka\.kafka|kafka\.server|/kafka'                       'Apache Kafka'
  'solr'                                                    'Apache Solr'
  'sonatype|nexus'                                          'Sonatype Nexus'
  'sonarqube|org\.sonar\.'                                  'SonarQube'
  'teamcity'                                                'JetBrains TeamCity'
  'org\.apache\.cassandra'                                  'Apache Cassandra'
  'org\.apache\.spark'                                      'Apache Spark'
  'org\.apache\.flink'                                      'Apache Flink'
  'org\.apache\.nifi'                                       'Apache NiFi'
  'org\.apache\.hadoop'                                     'Apache Hadoop'
  'jboss|wildfly'                                           'WildFly / JBoss EAP'
  'weblogic'                                                'Oracle WebLogic'
  'catalina|tomcat'                                         'Apache Tomcat'
  'jetty'                                                   'Eclipse Jetty'
  'org\.springframework\.boot|spring-boot'                  'Spring Boot app'
  'gradle'                                                  'Gradle daemon'
  'plexus-classworlds|maven'                                'Maven'
  'jetbrains|intellij|/idea|pycharm'                        'JetBrains IDE'
)

# ------------------------------------------------------------------ helpers
usage() { awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; }

parse_args() {
  while [ $# -gt 0 ]; do
    case $1 in
      --no-disk)  DO_DISK=0 ;;
      --paths)    [ $# -ge 2 ] || { echo "--paths needs a value" >&2; exit 3; }
                  read -r -a SCAN_PATHS <<<"$2"; shift ;;
      --attach)   DO_ATTACH=1 ;;
      --csv)      [ $# -ge 2 ] || { echo "--csv needs a file name" >&2; exit 3; }
                  CSV_FILE=$2; shift ;;
      --no-color) USE_COLOR=0 ;;
      -h|--help)  usage; exit 0 ;;
      *)          echo "Unknown option: $1 (see --help)" >&2; exit 3 ;;
    esac
    shift
  done
}

setup_colors() {
  if [ "$USE_COLOR" = 1 ] && [ -t 1 ]; then
    C_RED=$'\e[1;31m' C_YEL=$'\e[1;33m' C_GRN=$'\e[1;32m' C_CYN=$'\e[1;36m' C_B=$'\e[1m' C_0=$'\e[0m'
  else
    C_RED="" C_YEL="" C_GRN="" C_CYN="" C_B="" C_0=""
  fi
}

section() { printf '\n%s== %s ==%s\n' "$C_B" "$1" "$C_0"; }
kv()      { printf '   %-10s: %s\n' "$1" "$2"; }
kvm()     { # key + multi-line value
  local first=1 l
  while IFS= read -r l; do
    if [ $first = 1 ]; then printf '   %-10s: %s\n' "$1" "$l"; first=0
    else printf '   %-10s  %s\n' "" "$l"; fi
  done <<<"$2"
}
status_color() {
  case $1 in CRITICAL) printf %s "$C_RED" ;; OK) printf %s "$C_GRN" ;; CHECK) printf %s "$C_CYN" ;; *) printf %s "$C_YEL" ;; esac
}

csv_row() {
  [ -n "$CSV_FILE" ] || return 0
  local f out=() IFS=,
  for f in "$@"; do f=${f//$'\n'/ | }; f=${f//\"/\"\"}; out+=("\"$f\""); done
  printf '%s\n' "${out[*]}" >>"$CSV_FILE"
}

run_as() { # uid gid cmd... : run a command as the owner of the target JVM (needed by jcmd)
  local uid=$1 gid=$2; shift 2
  if [ "$(id -u)" = "$uid" ]; then "$@"
  elif command -v setpriv >/dev/null 2>&1; then setpriv --reuid="$uid" --regid="$gid" --clear-groups "$@"
  elif command -v runuser >/dev/null 2>&1; then runuser -u "$(id -nu "$uid")" -- "$@"
  else return 1; fi
}

# ------------------------------------------------------------------ versions
# "17.0.21.1+4-LTS" -> 17.0.21.1 ; "1.8.0_412-b08" -> 8.0.412 ; "21" -> 21
norm_version() {
  local v=${1//\"/}
  v=${v%%[+ ]*}
  v=${v%%-*}
  if [[ $v == 1.[0-9]* ]]; then v=${v#1.}; fi
  v=${v//_/.}
  [[ $v =~ ^[0-9]+(\.[0-9]+)*$ ]] && printf '%s' "$v"
}

ver_lt() { # true if $1 < $2 (dotted numbers, missing parts count as 0)
  local IFS=. i x y
  local -a a b
  read -r -a a <<<"$1"; read -r -a b <<<"$2"
  local n=${#a[@]}; (( ${#b[@]} > n )) && n=${#b[@]}
  for ((i = 0; i < n; i++)); do
    x=${a[i]:-0}; y=${b[i]:-0}
    (( 10#$x < 10#$y )) && return 0
    (( 10#$x > 10#$y )) && return 1
  done
  return 1
}

# sets VSTATE (affected | eol | fixed | safe | unknown) and VNEED
classify() {
  local v=$1 perf=$2 graal=$3 major
  VSTATE=unknown VNEED=""
  [ -n "$v" ] || return 0
  major=${v%%.*}
  if [[ $graal == 21.3.* ]] && (( major >= 17 )); then        # Oracle GraalVM Enterprise 21.3
    if ver_lt "$graal" 21.3.20.1; then VSTATE=affected VNEED="GraalVM Enterprise 21.3.20.1 or later"
    else VSTATE=fixed; fi
    return 0
  fi
  case $major in
    [1-7]|9|10|11|12|13|14|15|16) VSTATE=safe ;;
    8)  if [ "$perf" = 1 ]; then VSTATE=affected VNEED="8u513-perf (Oracle Java 8 Performance Pack)"
        else VSTATE=safe; fi ;;
    17) if ver_lt "$v" "$FIRST_AFFECTED_17"; then VSTATE=safe
        elif ver_lt "$v" "${FIXED[17]}"; then VSTATE=affected VNEED="${FIXED[17]} or later"
        else VSTATE=fixed; fi ;;
    21|25|27)
        if ver_lt "$v" "${FIXED[$major]}"; then VSTATE=affected VNEED="${FIXED[$major]} or later"
        else VSTATE=fixed; fi ;;
    18|19|20|22|23|24|26)
        VSTATE=eol VNEED="a supported line: 21.0.13.1+, 25.0.5.1+ or 27.0.1.1+" ;;
    *)  VSTATE=unknown ;;
  esac
}

# ------------------------------------------------------------------ system facts
check_cpu() {
  local flags f missing=()
  ARCH=$(uname -m)
  CPU_MODEL=$(grep -m1 '^model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2- | sed 's/^ *//')
  flags=" $(grep -m1 '^flags' /proc/cpuinfo 2>/dev/null | cut -d: -f2-) "
  for f in avx512f avx512bw bmi2; do [[ $flags == *" $f "* ]] || missing+=("$f"); done
  [[ $flags == *" avx512vbmi "* || $flags == *" avx512_vbmi "* ]] || missing+=("avx512vbmi")
  if [ "$ARCH" != x86_64 ]; then
    CPU_VULN=0 CPU_NOTE="$ARCH - not affected (the bug is x86-64 only)"
  elif [ ${#missing[@]} -eq 0 ]; then
    CPU_VULN=1 CPU_NOTE="has AVX-512 VBMI - this machine CAN trigger the bug"
  else
    CPU_VULN=0 CPU_NOTE="no ${missing[*]} - this machine cannot trigger the bug"
  fi
}

detect_os() {
  local id="" like=""
  OS_NAME="unknown"
  if [ -r /etc/os-release ]; then
    id=$(. /etc/os-release; printf '%s' "${ID:-}")
    like=$(. /etc/os-release; printf '%s' "${ID_LIKE:-}")
    OS_NAME=$(. /etc/os-release; printf '%s' "${PRETTY_NAME:-unknown}")
  fi
  PKG_UPD="<package manager> update"
  case " $id $like " in
    *" debian "*|*" ubuntu "*) PKG_UPD="apt-get update && sudo apt-get install --only-upgrade" ;;
    *" alpine "*)              PKG_UPD="apk upgrade" ;;
    *suse*)                    PKG_UPD="zypper update" ;;
    *" rhel "*|*" fedora "*|*" centos "*|*" amzn "*|*" rocky "*|*" almalinux "*|*" ol "*)
      if command -v dnf >/dev/null 2>&1; then PKG_UPD="dnf upgrade"; else PKG_UPD="yum update"; fi ;;
  esac
}

# ------------------------------------------------------------------ JVM facts
java_home_of() { # .../lib/server/libjvm.so -> JDK/JRE home
  local h
  h=$(sed -E 's#/lib/([^/]+/)?(server|client|minimal|zero|j9vm|default|compressedrefs)/libjvm\.so$##' <<<"$1")
  [ "$h" = "$1" ] && h=$(dirname -- "$1")
  printf '%s' "$h"
}

rel_get() { grep -m1 "^$2=" "$1" 2>/dev/null | cut -d= -f2- | tr -d '"\r'; }

# $1 = path prefix (/proc/PID/root for running JVMs, "" for disk), $2 = java home, $3 = "exec" to allow running bin/java
# sets J_RAW J_VER J_IMPL J_GRAAL J_VM J_PERF
read_java_info() {
  local pre=$1 home=$2 rf="$1$2/release" out
  J_RAW="" J_VER="" J_IMPL="" J_GRAAL="" J_VM="HotSpot" J_PERF=0
  # Java 8 JDK layout: <jdk>/jre/lib/amd64/server/libjvm.so with the release file in <jdk>
  if [ ! -r "$rf" ] && [[ $home == */jre ]] && [ -r "$pre${home%/jre}/release" ]; then rf="$pre${home%/jre}/release"; fi
  if [ -r "$rf" ]; then
    J_RAW=$(rel_get "$rf" JAVA_RUNTIME_VERSION)
    [ -n "$J_RAW" ] || J_RAW=$(rel_get "$rf" JAVA_VERSION)
    J_IMPL=$(rel_get "$rf" IMPLEMENTOR)
    J_GRAAL=$(rel_get "$rf" GRAALVM_VERSION)
    grep -qi 'openj9' "$rf" && J_VM="OpenJ9"
    grep -Eqi '^(JAVA_VERSION|JAVA_RUNTIME_VERSION|IMPLEMENTOR_VERSION)=.*perf' "$rf" && J_PERF=1
  fi
  if [ -z "$J_RAW" ] && [ "${3:-}" = exec ] && [ -x "$pre$home/bin/java" ]; then
    out=$(env -u JAVA_TOOL_OPTIONS -u _JAVA_OPTIONS -u JDK_JAVA_OPTIONS timeout 10 "$pre$home/bin/java" -version 2>&1)
    J_RAW=$(grep -m1 -oE 'version "[^"]+"' <<<"$out" | cut -d'"' -f2)
    grep -qi openj9 <<<"$out" && J_VM="OpenJ9"
    grep -qi perf <<<"$out" && J_PERF=1
  fi
  J_VER=$(norm_version "$J_RAW")
}

# stopgap flags in effect, from a string of JVM options (last occurrence wins, as in the JVM)
mitigation_of() {
  local b64 avx dis m=""
  b64=$(grep -oE -- '-XX:[+-]UseBASE64Intrinsics' <<<"$1" | tail -1)
  avx=$(grep -oE -- '-XX:UseAVX=[0-9]+' <<<"$1" | tail -1)
  dis=$(grep -oE -- '-XX:DisableIntrinsic=[^ ]+' <<<"$1" | tail -1)
  [ "$b64" = "-XX:-UseBASE64Intrinsics" ] && m="-XX:-UseBASE64Intrinsics"
  if [ -n "$avx" ] && (( ${avx##*=} <= 2 )); then m="${m:+$m }$avx"; fi
  [[ $dis == *_base64_decodeBlock* ]] && m="${m:+$m }-XX:DisableIntrinsic=_base64_decodeBlock"
  printf '%s' "$m"
}

# ask the live JVM via jcmd; sets A_VER A_FLAGS_OK A_MITIG A_NOTE
attach_check() {
  local pid=$1 uid=$2 gid=$3 home=$4 jc out b64 avx dis
  A_VER="" A_FLAGS_OK=0 A_MITIG="" A_NOTE=""
  if [ -x "$home/bin/jcmd" ]; then jc="$home/bin/jcmd"; else jc=$(command -v jcmd 2>/dev/null); fi
  if [ -z "$jc" ]; then A_NOTE="attach skipped: no jcmd available (JRE only)"; return 0; fi
  out=$(run_as "$uid" "$gid" env -u JAVA_TOOL_OPTIONS -u _JAVA_OPTIONS -u JDK_JAVA_OPTIONS timeout 15 "$jc" "$pid" VM.version 2>&1)
  A_VER=$(grep -m1 -oE '^JDK [0-9][^[:space:]]*' <<<"$out" | cut -d' ' -f2)
  if [ -z "$A_VER" ]; then A_NOTE="attach failed: $(tail -1 <<<"$out" | cut -c1-100)"; return 0; fi
  out=$(run_as "$uid" "$gid" env -u JAVA_TOOL_OPTIONS -u _JAVA_OPTIONS -u JDK_JAVA_OPTIONS timeout 15 "$jc" "$pid" VM.flags -all 2>/dev/null)
  b64=$(grep -m1 -E '[[:space:]]UseBASE64Intrinsics[[:space:]]' <<<"$out" | grep -oE 'true|false' | head -1)
  avx=$(grep -m1 -E '[[:space:]]UseAVX[[:space:]]' <<<"$out" | grep -oE '=[[:space:]]*[0-9]+' | tr -dc '0-9')
  dis=$(grep -m1 -E '[[:space:]]DisableIntrinsic[[:space:]]' <<<"$out")
  { [ -n "$b64" ] || [ -n "$avx" ]; } && A_FLAGS_OK=1
  [ "$b64" = false ] && A_MITIG="UseBASE64Intrinsics=false"
  if [ -n "$avx" ] && (( avx <= 2 )); then A_MITIG="${A_MITIG:+$A_MITIG, }UseAVX=$avx"; fi
  [[ $dis == *_base64_decodeBlock* ]] && A_MITIG="${A_MITIG:+$A_MITIG, }DisableIntrinsic=_base64_decodeBlock"
  A_NOTE="version and flags read from the live JVM via jcmd"
}

# sets CT_RUNTIME CT_ID CT_NAME CT_IMAGE for a PID
container_info() {
  local cg out=""
  CT_RUNTIME="" CT_ID="" CT_NAME="" CT_IMAGE=""
  cg=$(cat "/proc/$1/cgroup" 2>/dev/null) || return 0
  CT_ID=$(grep -oE '[0-9a-f]{64}' <<<"$cg" | tail -1)
  case $cg in
    *kubepods*)                       CT_RUNTIME=kubernetes ;;
    *docker*)                         CT_RUNTIME=docker ;;
    *libpod*)                         CT_RUNTIME=podman ;;
    *crio*|*containerd*)              CT_RUNTIME=containerd ;;
    */lxc/*|*lxc.payload*)            CT_RUNTIME=lxc ;;
  esac
  if [ -z "$CT_ID" ] && [ "$CT_RUNTIME" != lxc ]; then CT_RUNTIME=""; return 0; fi
  [ -n "$CT_ID" ] || return 0
  if command -v docker >/dev/null 2>&1; then
    out=$(timeout 5 docker inspect -f '{{.Name}}|{{.Config.Image}}' "$CT_ID" 2>/dev/null)
  fi
  if [ -z "$out" ] && command -v podman >/dev/null 2>&1; then
    out=$(timeout 5 podman inspect -f '{{.Name}}|{{.ImageName}}' "$CT_ID" 2>/dev/null)
  fi
  if [ -z "$out" ] && command -v crictl >/dev/null 2>&1; then
    out=$(timeout 5 crictl inspect -o go-template --template \
      '{{index .status.labels "io.kubernetes.pod.namespace"}}/{{index .status.labels "io.kubernetes.pod.name"}} ({{.status.metadata.name}})|{{.status.image.image}}' \
      "$CT_ID" 2>/dev/null)
  fi
  if [ -n "$out" ]; then CT_NAME=${out%%|*}; CT_NAME=${CT_NAME#/}; CT_IMAGE=${out#*|}; fi
}

unit_of() { grep -oE '[^/]+\.(service|scope)' "/proc/$1/cgroup" 2>/dev/null | tail -1; }

product_of() {
  local s=${1,,} i
  for ((i = 0; i < ${#PRODUCT_RULES[@]}; i += 2)); do
    if [[ $s =~ ${PRODUCT_RULES[i]} ]]; then printf '%s' "${PRODUCT_RULES[i+1]}"; return 0; fi
  done
}

app_from_argv() { # uses global ARGV
  local i a skip=0
  for ((i = 1; i < ${#ARGV[@]}; i++)); do
    a=${ARGV[i]}
    if [ $skip = 1 ]; then skip=0; continue; fi
    case $a in
      -jar)  if (( i + 1 < ${#ARGV[@]} )); then printf 'Java app (%s)' "$(basename -- "${ARGV[i+1]}")"; return 0; fi ;;
      -m|--module) if (( i + 1 < ${#ARGV[@]} )); then printf 'Java app (module %s)' "${ARGV[i+1]%%/*}"; return 0; fi ;;
      -cp|-classpath|--class-path|-p|--module-path|--add-modules|--add-opens|--add-exports|--add-reads|--patch-module|--upgrade-module-path|--limit-modules) skip=1 ;;
      -*|@*) ;;
      *) printf 'Java app (%s)' "$a"; return 0 ;;
    esac
  done
  printf 'Java app'
}

product_note() {
  case $1 in
    Keycloak) echo "Pre-auth RCE demonstrated by Calif on default Keycloak. Official images 26.8.2-3 and later ship the fixed OpenJDK 21.0.13.1." ;;
    "Atlassian Jira"|"Atlassian Confluence") echo "Pre-auth RCE demonstrated by Calif on default installs. Data Center: apply Atlassian's fixed release; Atlassian's interim workaround is disabling AVX-512 (-XX:UseAVX=2)." ;;
    "Atlassian Bitbucket"|"Atlassian Bamboo"|"Atlassian Crowd") echo "Listed as affected by Atlassian (Data Center). Apply Atlassian's fixed release; interim workaround: -XX:UseAVX=2." ;;
    Jenkins) echo "Pre-auth RCE demonstrated by Calif on default Jenkins. Fix: move the controller to a fixed Java and restart." ;;
    "Jenkins agent") echo "Agent JVM - update its Java too (the controller is the bigger risk)." ;;
    "JFrog Artifactory"|PingFederate) echo "Pre-auth RCE demonstrated by Calif on default installs - top priority." ;;
    Elasticsearch|OpenSearch) echo "Runs on its bundled JDK. Stopgap: put -XX:-UseBASE64Intrinsics in config/jvm.options.d/java4shell.options (JAVA_TOOL_OPTIONS is ignored; the file name must end in .options)." ;;
    "Elastic Logstash") echo "Per Elastic, only the elastic_integration filter path is exposed, and only to a crash." ;;
    "Apache Kafka"|"Kafka Connect"|"Apache Solr"|Gerrit|Spinnaker) echo "RCE by logged-in users demonstrated by Calif (Kafka broker, Solr, Gerrit, Spinnaker)." ;;
    "Apache Tomcat") echo "Tomcat BASIC authentication decodes attacker-supplied Base64 before login - check which apps it hosts." ;;
    "Spring Boot app") echo "Calif ran code on a sample Spring Boot app; exposure depends on whether it decodes untrusted Base64 (Basic auth, JWTs, uploads)." ;;
    PaperCut) echo "PaperCut NG/MF 25.x/26.x are affected; check PaperCut's advisory for the maintenance release." ;;
    "JetBrains IDE"|"Gradle daemon"|Maven) echo "Developer tool - main risk is outbound TLS to a malicious server. Update its runtime." ;;
  esac
}

is_bundled() { # heuristic: true if this Java looks like it ships inside some product
  local h=${1,,} b p
  local jdkname='^(jdk|jre|java|openjdk|zulu|temurin|corretto|amazon-corretto|graalvm|semeru|ibm-java|microsoft-jdk|msopenjdk|sapmachine|liberica|bellsoft)'
  [[ $h =~ ^(/usr/lib/jvm|/usr/lib64/jvm|/usr/java|/usr/local/(java|jdk|openjdk)|/opt/(java|jdk|openjdk|jre|zulu|temurin|corretto|graalvm|semeru|microsoft|sapmachine|liberica)|.*/\.sdkman/|.*/\.jdks/) ]] && return 1
  b=${h##*/}; p=${h%/*}; p=${p##*/}
  [[ $b =~ $jdkname.*[0-9] ]] && return 1                       # e.g. /srv/jdk-17.0.9
  [[ $b =~ ^(jre|jdk)$ && $p =~ $jdkname.*[0-9] ]] && return 1   # e.g. /srv/jdk1.8.0_511/jre
  return 0
}

# ------------------------------------------------------------------ packages
# sets PKG PKG_VER PKG_SET (all installed packages built from the same source, so they upgrade together)
pkg_of() {
  local f=$1 out src
  PKG="" PKG_VER="" PKG_SET=""
  [ -e "$f" ] || return 0
  if command -v dpkg-query >/dev/null 2>&1; then
    out=$(dpkg-query -S "$f" 2>/dev/null | grep -v '^diversion' | head -1)
    [ -n "$out" ] || out=$(dpkg-query -S "$(readlink -f -- "$f")" 2>/dev/null | grep -v '^diversion' | head -1)
    [ -n "$out" ] || return 0
    PKG=${out%%:*}; PKG=${PKG%%,*}
    PKG_VER=$(dpkg-query -W -f='${Version}\n' "$PKG" 2>/dev/null | head -1)
    src=$(dpkg-query -W -f='${source:Package}\n' "$PKG" 2>/dev/null | head -1)
    [ -n "$src" ] && PKG_SET=$(dpkg-query -W -f='${db:Status-Abbrev} ${Package} ${source:Package}\n' 2>/dev/null |
                               awk -v s="$src" '$1 ~ /^ii/ && $3 == s {print $2}' | sort -u | tr '\n' ' ')
  elif command -v rpm >/dev/null 2>&1; then
    out=$(rpm -qf --qf '%{NAME}|%{VERSION}-%{RELEASE}|%{SOURCERPM}\n' "$f" 2>/dev/null) || \
      out=$(rpm -qf --qf '%{NAME}|%{VERSION}-%{RELEASE}|%{SOURCERPM}\n' "$(readlink -f -- "$f")" 2>/dev/null) || return 0
    out=$(head -1 <<<"$out")
    PKG=${out%%|*}; out=${out#*|}; PKG_VER=${out%%|*}; src=${out#*|}
    PKG_SET=$(rpm -qa --qf '%{NAME} %{SOURCERPM}\n' 2>/dev/null | awk -v s="$src" '$2 == s {print $1}' | sort -u | tr '\n' ' ')
  elif command -v apk >/dev/null 2>&1; then
    out=$(apk info --who-owns "$f" 2>/dev/null | awk '{print $NF}')
    [ -n "$out" ] || return 0
    PKG=$(sed -E 's/^(.*)-([0-9][^-]*-r[0-9]+)$/\1/' <<<"$out")
    PKG_VER=$(sed -E 's/^(.*)-([0-9][^-]*-r[0-9]+)$/\2/' <<<"$out")
  fi
  PKG_SET=${PKG_SET% }
  [ -n "$PKG_SET" ] || PKG_SET=$PKG
}

pkg_has_cve_fix() { # does the package changelog mention the CVE? (catches distro backports)
  local p=$1 f
  if command -v dpkg-query >/dev/null 2>&1; then
    for f in "/usr/share/doc/$p/changelog.Debian.gz" "/usr/share/doc/$p/changelog.gz"; do
      [ -r "$f" ] && zgrep -q "$CVE" "$f" 2>/dev/null && return 0
    done
  elif command -v rpm >/dev/null 2>&1; then
    rpm -q --changelog "$p" 2>/dev/null | grep -q "$CVE" && return 0
  fi
  return 1
}

# ------------------------------------------------------------------ verdict
# in: KIND J_* DELETED MITIG ENV_OK LIVE_NOTE PKG* CT_* JHOME PRODUCT UNIT PID PUSER
# out: STATUS REASON ACTION SHORT
evaluate() {
  local v restart backport=0
  classify "$J_VER" "$J_PERF" "$J_GRAAL"
  if [[ $VSTATE == affected || $VSTATE == eol ]] && [ -n "$PKG" ] && pkg_has_cve_fix "$PKG"; then
    VSTATE=fixed backport=1
  fi
  v=${J_VER:-unknown}

  if [ "$J_VM" = OpenJ9 ]; then
    STATUS=CHECK REASON="Eclipse OpenJ9 VM, not HotSpot - not covered by the OpenJDK advisory; check IBM Semeru's advisory"
  else
    case $VSTATE in
      safe)
        STATUS=OK REASON="Java $v is not affected by $CVE"
        [ "$DELETED" = 1 ] && REASON+=" (an update was installed since this process started - restart when convenient)" ;;
      fixed)
        if [ "$DELETED" = 1 ]; then
          STATUS=RESTART REASON="Java on disk is now $v (fixed), but this process still runs the old copy it started with"
        else
          STATUS=OK REASON="Java $v includes the fix"
        fi
        [ $backport = 1 ] && REASON+=" (distro backport: package changelog mentions $CVE)" ;;
      affected|eol)
        if [ "$VSTATE" = eol ]; then REASON="Java $v is an end-of-life line (newer than 17.0.6, gets no fixes) - move to $VNEED"
        else REASON="Java $v is affected - needs $VNEED"; fi
        if [ "$KIND" = disk ]; then
          STATUS=UPDATE REASON+=" (installed, not running right now)"
        elif [ -n "$MITIG" ]; then
          STATUS=MITIGATED REASON+="; stopgap active ($MITIG)"
        elif [ "$CPU_VULN" = 1 ]; then
          STATUS=CRITICAL REASON+="; this CPU can trigger the bug and no stopgap is set"
          [ "$ENV_OK" = 0 ] && REASON+=" (could not read its environment - run as root to check JAVA_TOOL_OPTIONS)"
        else
          STATUS=UPDATE REASON+="; this CPU can't trigger the bug, but update anyway (the same runtime or image may run on hardware that can)"
        fi ;;
      *)
        STATUS=CHECK
        if [ -z "$J_VER" ]; then REASON="could not determine the Java version"
        else REASON="Java $v is not covered by the advisory - check your Java vendor"; fi ;;
    esac
  fi
  [ -n "${LIVE_NOTE:-}" ] && REASON+=" [$LIVE_NOTE]"

  if [ "$KIND" = disk ]; then restart="restart whatever uses it"
  elif [ -n "$CT_RUNTIME" ]; then restart="redeploy container ${CT_NAME:-${CT_ID:0:12}}"
  elif [[ $UNIT == *.service ]]; then restart="sudo systemctl restart $UNIT"
  else restart="restart PID $PID (user $PUSER, not a systemd service)"; fi

  case $STATUS in
    OK)      ACTION="Nothing to do." SHORT="ok" ;;
    CHECK)   ACTION="Check manually against your Java vendor's advisory." SHORT="check manually: $REASON" ;;
    RESTART) ACTION="Restart so it loads the updated Java: $restart" SHORT="$restart"
             if [ "$CPU_VULN" = 1 ] && [ -z "$MITIG" ]; then REASON+="; it stays exploitable until restarted"; fi ;;
    *)
      if [ -n "$CT_RUNTIME" ]; then
        ACTION="Rebuild image ${CT_IMAGE:-(unknown)} on a base image / vendor release that ships Java $VNEED, then $restart."
        SHORT="rebuild + redeploy image ${CT_IMAGE:-?}"
      elif [ -n "$PKG" ]; then
        ACTION="Update the OS package(s): sudo $PKG_UPD $PKG_SET"$'\n'"then: $restart"
        SHORT="update package $PKG ($PKG_VER), then $restart"
      elif is_bundled "$JHOME"; then
        if [ -n "$PRODUCT" ] && [[ $PRODUCT != "Java app"* ]]; then
          ACTION="This Java ships inside $PRODUCT ($JHOME). Install $PRODUCT's fixed release (or swap in a fixed JDK the vendor-supported way), then $restart"
          SHORT="update $PRODUCT (bundled Java at $JHOME)"
        else
          ACTION="This Java appears to be bundled with an application in ${JHOME%/*}. Install that vendor's fixed release (or swap in Java $VNEED the vendor-supported way), then $restart"
          SHORT="update the application that bundles $JHOME"
        fi
      else
        ACTION="Standalone JDK at $JHOME (not from a package). Replace it with Java $VNEED from ${J_IMPL:-your Java vendor}, then $restart"
        SHORT="replace JDK at $JHOME with $VNEED"
        [ "$KIND" = disk ] && ACTION+=$'\n'"If nothing uses it any more, removing it also works."
      fi
      if [ "$STATUS" = CRITICAL ] || { [ "$STATUS" = UPDATE ] && [ "$KIND" = running ]; }; then
        if [ -n "$CT_RUNTIME" ]; then
          ACTION+=$'\n'"Stopgap until then: add -XX:-UseBASE64Intrinsics to the app's JVM options (or JAVA_TOOL_OPTIONS) in the container/pod spec and redeploy."
        else
          ACTION+=$'\n'"Stopgap until then: add -XX:-UseBASE64Intrinsics to this JVM's options and restart."
        fi
      fi ;;
  esac

  case $STATUS in
    CRITICAL) EXIT=2 ;;
    RESTART)  if [ "$CPU_VULN" = 1 ] && [ -z "$MITIG" ]; then EXIT=2; elif [ $EXIT -lt 1 ]; then EXIT=1; fi ;;
    UPDATE|MITIGATED|CHECK) [ $EXIT -lt 1 ] && EXIT=1 ;;
  esac
}

# ------------------------------------------------------------------ scans
scan_processes() {
  section "Running Java processes"
  local d line rc jvmlib envs jto jdko jo cmd label col note uid gid
  for d in /proc/[0-9]*; do
    PID=${d#/proc/}
    line=$(grep -m1 -E '/libjvm\.so( \(deleted\))?$' "$d/maps" 2>/dev/null); rc=$?
    if [ $rc -ne 0 ]; then
      if [ $rc -eq 2 ] && [ "$(cat "$d/comm" 2>/dev/null)" = java ]; then N_SKIPPED=$((N_SKIPPED + 1)); fi
      continue
    fi
    N_RUN=$((N_RUN + 1))
    KIND=running
    jvmlib=$(awk '{p=$6; for (i = 7; i <= NF; i++) p = p " " $i; print p}' <<<"$line")
    DELETED=0
    if [[ $jvmlib == *" (deleted)" ]]; then DELETED=1; jvmlib=${jvmlib% (deleted)}; fi
    JHOME=$(java_home_of "$jvmlib")
    uid=$(stat -c %u "$d" 2>/dev/null); gid=$(stat -c %g "$d" 2>/dev/null); PUSER=$(stat -c %U "$d" 2>/dev/null)
    ARGV=()
    mapfile -d '' -t ARGV 2>/dev/null <"$d/cmdline"
    cmd="${ARGV[*]}"
    ENV_OK=0 envs=""
    if envs=$(tr '\0' '\n' 2>/dev/null <"$d/environ"); then ENV_OK=1; fi

    container_info "$PID"
    if [ -n "$CT_RUNTIME" ] && [ -z "$CT_NAME" ]; then CT_NAME=$(sed -n 's/^HOSTNAME=//p' <<<"$envs" | head -1); fi
    UNIT=""; [ -n "$CT_RUNTIME" ] || UNIT=$(unit_of "$PID")

    if [ -n "$CT_RUNTIME" ]; then
      read_java_info "/proc/$PID/root" "$JHOME" noexec
      PKG="" PKG_VER="" PKG_SET=""
    else
      read_java_info "/proc/$PID/root" "$JHOME" exec
      pkg_of "$jvmlib"
      SEEN_HOME[$(readlink -f -- "$JHOME" 2>/dev/null || printf '%s' "$JHOME")]=1
    fi
    grep -q 'libj9vm' "$d/maps" 2>/dev/null && J_VM=OpenJ9

    PRODUCT=$(product_of "$cmd $JHOME $UNIT ${CT_IMAGE:-}")
    [ -n "$PRODUCT" ] || PRODUCT=$(app_from_argv)

    jto=$(sed -n 's/^JAVA_TOOL_OPTIONS=//p' <<<"$envs")
    jdko=$(sed -n 's/^JDK_JAVA_OPTIONS=//p' <<<"$envs")
    jo=$(sed -n 's/^_JAVA_OPTIONS=//p' <<<"$envs")
    MITIG=$(mitigation_of "$jto $jdko $cmd $jo")

    LIVE_NOTE=""
    if [ "$DO_ATTACH" = 1 ]; then
      if [ -n "$CT_RUNTIME" ]; then
        LIVE_NOTE="attach skipped for containers; check with: <docker|kubectl> exec ... jcmd 1 VM.flags -all"
      else
        attach_check "$PID" "$uid" "$gid" "$JHOME"
        LIVE_NOTE=$A_NOTE
        if [ -n "$A_VER" ]; then
          J_RAW=$A_VER J_VER=$(norm_version "$A_VER") DELETED=0
          [ "$A_FLAGS_OK" = 1 ] && MITIG=$A_MITIG
        fi
      fi
    fi

    evaluate
    col=$(status_color "$STATUS")
    if [ -n "$CT_RUNTIME" ]; then label="$PRODUCT [container ${CT_NAME:-${CT_ID:0:12}}]"
    else label="$PRODUCT [PID $PID${UNIT:+, $UNIT}]"; fi

    if [ "$STATUS" = OK ]; then
      printf '\n%s[OK]%s PID %s  %s - %s\n' "$col" "$C_0" "$PID" "$PRODUCT" "$REASON"
    else
      printf '\n%s[%s]%s PID %s  %s%s%s\n' "$col" "$STATUS" "$C_0" "$PID" "$C_B" "$PRODUCT" "$C_0"
      if [ -n "$CT_RUNTIME" ]; then
        kv "Container" "${CT_NAME:-?} ($CT_RUNTIME, id ${CT_ID:0:12}, image ${CT_IMAGE:-unknown})"
      else
        kv "Service" "${UNIT:-none} (user $PUSER)"
      fi
      kv "Java" "$JHOME${CT_RUNTIME:+ (path inside the container)}"
      kv "Version" "${J_RAW:-unknown}${J_IMPL:+ ($J_IMPL)}${PKG:+ - package $PKG $PKG_VER}"
      kv "Status" "$REASON"
      if [ "$ENV_OK" = 1 ] || [ -n "$MITIG" ]; then kv "Stopgap" "${MITIG:-none}"
      else kv "Stopgap" "${MITIG:-none on the command line (environment not readable)}"; fi
      note=$(product_note "$PRODUCT"); [ -n "$note" ] && kv "Note" "$note"
      kvm "Fix" "$ACTION"
      if [ ${#cmd} -gt 220 ]; then kv "Command" "${cmd:0:220} ..."; else kv "Command" "$cmd"; fi
    fi
    R_STATUS+=("$STATUS") R_KIND+=(running) R_LABEL+=("$label") R_SHORT+=("$SHORT")
    csv_row "$HOST" running "$STATUS" "$PID" "$UNIT" "$CT_NAME" "$CT_IMAGE" "$PRODUCT" "$JHOME" "$J_IMPL" "$J_RAW" "$MITIG" "$PKG $PKG_VER" "$REASON" "$ACTION"
  done
  [ $N_RUN -gt 0 ] || echo "No running JVMs found."
  if [ $N_SKIPPED -gt 0 ]; then
    printf '%s%d java process(es) could not be inspected (permission denied) - run as root.%s\n' "$C_YEL" "$N_SKIPPED" "$C_0"
  fi
}

scan_disk() {
  section "Java installed on disk (not running)"
  echo "Scanning ${SCAN_PATHS[*]} for Java runtimes (this can take a minute) ..."
  local f real col total=0 inuse=0
  local -a lo=()
  command -v nice >/dev/null 2>&1 && lo+=(nice -n 19)
  command -v ionice >/dev/null 2>&1 && lo+=(ionice -c3)
  while IFS= read -r f; do
    JHOME=$(java_home_of "$f")
    real=$(readlink -f -- "$JHOME" 2>/dev/null || printf '%s' "$JHOME")
    [ -n "${DISK_DONE[$real]:-}" ] && continue
    DISK_DONE[$real]=1
    total=$((total + 1))
    if [ -n "${SEEN_HOME[$real]:-}" ]; then inuse=$((inuse + 1)); continue; fi
    N_DISK=$((N_DISK + 1))
    KIND=disk DELETED=0 MITIG="" ENV_OK=1 LIVE_NOTE="" UNIT="" PID="" PUSER=""
    CT_RUNTIME="" CT_ID="" CT_NAME="" CT_IMAGE=""
    read_java_info "" "$JHOME" exec
    pkg_of "$f"
    PRODUCT=$(product_of "$JHOME")
    evaluate
    col=$(status_color "$STATUS")
    if [ "$STATUS" = OK ]; then
      printf '%s[OK]%s %s - %s\n' "$col" "$C_0" "$JHOME" "$REASON"
    else
      printf '\n%s[%s]%s %s%s%s\n' "$col" "$STATUS" "$C_0" "$C_B" "$JHOME" "$C_0"
      kv "Version" "${J_RAW:-unknown}${J_IMPL:+ ($J_IMPL)}${PKG:+ - package $PKG $PKG_VER}${PRODUCT:+ - looks like part of $PRODUCT}"
      kv "Status" "$REASON"
      kvm "Fix" "$ACTION"
    fi
    R_STATUS+=("$STATUS") R_KIND+=(disk) R_LABEL+=("$JHOME (not running)") R_SHORT+=("$SHORT")
    csv_row "$HOST" disk "$STATUS" "" "" "" "" "$PRODUCT" "$JHOME" "$J_IMPL" "$J_RAW" "" "$PKG $PKG_VER" "$REASON" "$ACTION"
  done < <(${lo[@]+"${lo[@]}"} find "${SCAN_PATHS[@]}" \
             \( -path /proc -o -path /sys -o -path /dev -o -path /run \
                -o -path /var/lib/docker -o -path /var/lib/containerd -o -path /var/lib/containers -o -path /var/lib/kubelet \
                -o -fstype nfs -o -fstype nfs4 -o -fstype cifs -o -fstype smb3 -o -fstype fuse.sshfs -o -fstype autofs \) -prune \
             -o -type f -name 'libjvm.so' -print 2>/dev/null)
  printf '%d Java runtime(s) found on disk, %d of them in use by the running processes above.\n' "$total" "$inuse"
  echo "(Container images that are not running are not scanned - use your registry/image scanner for those.)"
}

list_packages() {
  section "Java packages from the OS package manager"
  local out="" p ver mark
  if command -v dpkg-query >/dev/null 2>&1; then
    out=$(dpkg-query -W -f='${db:Status-Abbrev} ${Package} ${Version}\n' 2>/dev/null | awk '$1 ~ /^ii/ {print $2, $3}' |
          grep -Ei '^(openjdk|temurin|zulu|java-|.*corretto|liberica|sapmachine|graalvm|semeru|msopenjdk|default-j(re|dk))' )
  elif command -v rpm >/dev/null 2>&1; then
    out=$(rpm -qa --qf '%{NAME} %{VERSION}-%{RELEASE}\n' 2>/dev/null |
          grep -Ei '^(java-[0-9.]+-openjdk|temurin|zulu|java-.*corretto|.*corretto|liberica|sapmachine|graalvm|semeru|msopenjdk|jre|jdk)' | sort)
  elif command -v apk >/dev/null 2>&1; then
    out=$(apk info -v 2>/dev/null | grep -Ei '^openjdk|^java-' | sort)
  fi
  if [ -z "$out" ]; then echo "No Java packages installed through the package manager."; return 0; fi
  while read -r p ver; do
    [ -n "$p" ] || continue
    mark=""; pkg_has_cve_fix "$p" && mark="  (changelog mentions $CVE)"
    printf '   %-40s %s%s\n' "$p" "$ver" "$mark"
  done <<<"$out"
}

print_header() {
  local virt
  printf '%sJava4Shell (%s) check%s - host %s - %s\n' "$C_B" "$CVE" "$C_0" "$HOST" "$(date '+%Y-%m-%d %H:%M %Z')"
  printf 'OS : %s, kernel %s\n' "$OS_NAME" "$(uname -r)"
  if [ "$CPU_VULN" = 1 ]; then printf 'CPU: %s\n     %s%s%s\n' "${CPU_MODEL:-unknown}" "$C_RED" "$CPU_NOTE" "$C_0"
  else printf 'CPU: %s\n     %s%s%s\n' "${CPU_MODEL:-unknown}" "$C_GRN" "$CPU_NOTE" "$C_0"; fi
  if virt=$(systemd-detect-virt --container 2>/dev/null) && [ "$virt" != none ]; then
    printf '%sRunning inside a %s container:%s only processes in this container are visible. Run the script on the host to see every service.\n' "$C_YEL" "$virt" "$C_0"
  elif virt=$(systemd-detect-virt --vm 2>/dev/null) && [ "$virt" != none ]; then
    printf '     (VM on %s: these are the CPU flags the hypervisor exposes; if this VM or its images can move to newer hardware, treat it as capable)\n' "$virt"
  fi
  if [ "$(id -u)" -ne 0 ]; then
    printf "%sNot running as root:%s other users' processes, containers and JVM environment variables can't be inspected. Re-run with sudo for a complete result.\n" "$C_YEL" "$C_0"
  fi
}

print_summary() {
  section "Summary - what needs to be updated"
  local s i n any=0 col
  local -A count=()
  for s in "${R_STATUS[@]}"; do count[$s]=$(( ${count[$s]:-0} + 1 )); done
  printf 'Running JVMs: %d | installed-only runtimes: %d | CPU: %s\n' "$N_RUN" "$N_DISK" "$CPU_NOTE"
  for s in CRITICAL RESTART MITIGATED UPDATE CHECK OK; do
    n=${count[$s]:-0}; [ "$n" -gt 0 ] && printf '   %s%-9s%s %d\n' "$(status_color "$s")" "$s" "$C_0" "$n"
  done
  echo
  for s in CRITICAL RESTART MITIGATED UPDATE CHECK; do
    for i in "${!R_STATUS[@]}"; do
      [ "${R_STATUS[i]}" = "$s" ] || continue
      any=1; col=$(status_color "$s")
      printf '%s%-9s%s %s\n          -> %s\n' "$col" "$s" "$C_0" "${R_LABEL[i]}" "${R_SHORT[i]}"
    done
  done
  [ $any = 1 ] || printf '%sNothing to update for %s on this host.%s\n' "$C_GRN" "$CVE" "$C_0"
  echo
  echo "Status key: CRITICAL = exploitable now, patch first | RESTART = fixed Java installed, process not restarted |"
  echo "            MITIGATED = stopgap flag set, still update | UPDATE = affected but not exploitable here right now |"
  echo "            CHECK = couldn't decide automatically"
  [ -n "$CSV_FILE" ] && echo "CSV written to $CSV_FILE"
}

main() {
  parse_args "$@"
  setup_colors
  [ "$(uname -s)" = Linux ] || { echo "This script is for Linux." >&2; exit 3; }
  if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
    echo "Needs bash 4.4 or newer." >&2; exit 3
  fi
  if [ -n "$CSV_FILE" ]; then
    printf '%s\n' '"host","kind","status","pid","service","container","image","product","java_home","vendor","java_version","stopgap","package","reason","action"' >"$CSV_FILE" ||
      { echo "Cannot write $CSV_FILE" >&2; exit 3; }
  fi
  detect_os
  check_cpu
  print_header
  scan_processes
  [ "$DO_DISK" = 1 ] && scan_disk
  list_packages
  print_summary
  exit "$EXIT"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
