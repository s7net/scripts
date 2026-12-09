#!/usr/bin/env bash
# float — manage Hetzner Cloud Floating IPs on Ubuntu servers that use netplan
# (systemd-networkd renderer). Pure bash; no python required.
#
#   bash float.sh            installs itself to /usr/local/bin/float, then opens the menu
#   float                    interactive menu
#   float <command> [opts]   non-interactive (see: float --help)
#
# Based on https://docs.hetzner.com/cloud/floating-ips/persistent-configuration/

set -Eeuo pipefail
shopt -s nullglob
umask 077

readonly FLOAT_VERSION="1.0.0"
readonly HEADER="# Managed by float — do not edit manually"
readonly MAX_BACKUPS=20

NETPLAN_FILE=${FLOAT_NETPLAN_FILE:-/etc/netplan/60-floating-ip.yaml}
STATE_DIR=${FLOAT_STATE_DIR:-/etc/float}
LOCK_FILE=${FLOAT_LOCK_FILE:-/run/lock/float.lock}
BIN_PATH=${FLOAT_BIN:-/usr/local/bin/float}
VERIFY_TIMEOUT=${FLOAT_VERIFY_TIMEOUT:-10}
DAD_TIMEOUT=${FLOAT_DAD_TIMEOUT:-10}
read -r -a NETPLAN_DIRS <<< "${FLOAT_NETPLAN_DIRS:-/etc/netplan /run/netplan /lib/netplan /usr/lib/netplan}"
DB_FILE=$STATE_DIR/floating-ips.db
BACKUP_DIR=$STATE_DIR/backups

# Options (set by parse_args).
OPT_YES=0 OPT_NO_APPLY=0 OPT_TRY="" OPT_FORCE=0 OPT_JSON=0 OPT_NO_TEST=0 OPT_HELP=0
OPT_IFACE="" OPT_LABEL="" LABEL_SET=0 OPT_PREFIX="" OPT_IP=""
ARGS=()

# Runtime state.
TMPFILES=()
LOCK_HELD=0
IMPORT_RENAMED=""
DB_IP=() DB_PFX=() DB_IF=() DB_LBL=() DB_CR=() DB_UP=()
OTHER_ADDR=()
declare -A LIVE_STATE=() LIVE_IP=() OTHER_DEVS=()
IP_ADDR="" IP_PREFIX="" PARSE_ERR="" DUP_MSG="" LABEL_ERR="" IFACE_ERR=""
V6_G=()

if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
  C_R=$'\e[31m' C_G=$'\e[32m' C_Y=$'\e[33m' C_B=$'\e[1m' C_D=$'\e[2m' C_0=$'\e[0m'
  C_C=$'\e[36m' C_M=$'\e[35m' C_BL=$'\e[34m'
else
  C_R="" C_G="" C_Y="" C_B="" C_D="" C_0="" C_C="" C_M="" C_BL=""
fi
# readline (read -e) needs escape codes wrapped in \001..\002 to measure the prompt.
rl() { if [[ -n $1 ]]; then printf '\001%s\002' "$1"; fi; }

# ---------------------------------------------------------------- output ----

info() { printf '%s\n' "$*"; }
ok()   { printf '%s✓%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '%sWarning:%s %s\n' "$C_Y" "$C_0" "$*" >&2; }
err()  { printf '%sError:%s %s\n' "$C_R" "$C_0" "$*" >&2; }
die()  { err "$*"; exit 1; }

cleanup() {
  if (( ${#TMPFILES[@]} )); then rm -f -- "${TMPFILES[@]}"; fi
}
on_err() { printf 'float: unexpected error (exit %s) at line %s\n' "$1" "$2" >&2; }
trap cleanup EXIT
trap 'on_err "$?" "$LINENO"' ERR

have() { command -v "$1" >/dev/null 2>&1; }
utc_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
is_tty() { [[ -t 0 && -t 1 ]]; }

# Sets REPLY to a new temp file that is removed on exit.
mktmp() {
  REPLY=$(mktemp "${TMPDIR:-/tmp}/float.XXXXXX")
  TMPFILES+=("$REPLY")
}

# Atomically replace $2 with the content of $1 (mode 600).
install_file() {
  local tmp
  tmp=$(mktemp "$(dirname -- "$2")/.float.XXXXXX")
  TMPFILES+=("$tmp")
  cat -- "$1" > "$tmp"
  chmod 600 "$tmp"
  mv -f -- "$tmp" "$2"
}

# True if both files have the same content; a missing file equals an empty one.
same_content() {
  if [[ ! -s $1 ]]; then [[ ! -s $2 ]]; return; fi
  [[ -f $2 ]] && cmp -s -- "$1" "$2"
}

same_file() { [[ $1 == "$2" || $1 -ef $2 ]]; }

confirm() {
  local a
  if (( OPT_YES )); then return 0; fi
  [[ -t 0 ]] || die "Not running on a terminal; re-run with -y to confirm."
  read -r -p "$1 [y/N]: " a || return 1
  [[ $a == [yY] || $a == [yY][eE][sS] ]]
}

# ---------------------------------------------------------- IP handling ----

_pwarn() { [[ $1 == quiet ]] || warn "$2"; }

# Parse "a.b.c.d" (no leading zeros) into REPLY as a 32-bit integer.
_v4_int() {
  local o n=0
  [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for o in "${BASH_REMATCH[@]:1:4}"; do
    if [[ $o == 0?* ]] || (( 10#$o > 255 )); then return 1; fi
    n=$(( n * 256 + 10#$o ))
  done
  REPLY=$n
}

_v4_str() { REPLY="$(( $1 >> 24 & 255 )).$(( $1 >> 16 & 255 )).$(( $1 >> 8 & 255 )).$(( $1 & 255 ))"; }

# Expand an IPv6 address into V6_G (8 integers). Returns 1 if invalid.
_v6_expand() {
  local a=$1 v4 head tail g i
  local -a hg=() tg=()
  V6_G=()
  [[ $a =~ ^[0-9a-f:.]+$ ]] || return 1
  if [[ $a == *.* ]]; then
    v4=${a##*:}
    _v4_int "$v4" || return 1
    a=${a%"$v4"}$(printf '%x:%x' $(( REPLY >> 16 )) $(( REPLY & 0xffff )))
  fi
  if [[ $a == *::* ]]; then
    head=${a%%::*} tail=${a#*::}
    if [[ $tail == *::* || $head == :* || $head == *: || $tail == :* || $tail == *: ]]; then return 1; fi
    if [[ -n $head ]]; then IFS=: read -r -a hg <<< "$head"; fi
    if [[ -n $tail ]]; then IFS=: read -r -a tg <<< "$tail"; fi
    (( ${#hg[@]} + ${#tg[@]} <= 7 )) || return 1
  else
    if [[ $a == :* || $a == *: ]]; then return 1; fi
    IFS=: read -r -a hg <<< "$a"
    (( ${#hg[@]} == 8 )) || return 1
  fi
  for g in "${hg[@]}"; do
    [[ $g =~ ^[0-9a-f]{1,4}$ ]] || return 1
    V6_G+=("$(( 16#$g ))")
  done
  for (( i = ${#hg[@]} + ${#tg[@]}; i < 8; i++ )); do V6_G+=(0); done
  for g in "${tg[@]}"; do
    [[ $g =~ ^[0-9a-f]{1,4}$ ]] || return 1
    V6_G+=("$(( 16#$g ))")
  done
}

# RFC 5952 text form of V6_G into REPLY.
_v6_compress() {
  local i bs=-1 bl=0 cs=-1 cl=0 h out=""
  for (( i = 0; i < 8; i++ )); do
    if (( V6_G[i] == 0 )); then
      if (( cs < 0 )); then cs=$i cl=1; else cl=$(( cl + 1 )); fi
      if (( cl > bl )); then bs=$cs bl=$cl; fi
    else
      cs=-1 cl=0
    fi
  done
  if (( bl < 2 )); then bs=-1; fi
  for (( i = 0; i < 8; i++ )); do
    if (( i == bs )); then
      out+="::"
      i=$(( i + bl - 1 ))
      continue
    fi
    printf -v h '%x' "${V6_G[i]}"
    if [[ -n $out && $out != *: ]]; then out+=":"; fi
    out+=$h
  done
  REPLY=$out
}

# Normalize a bare address (no prefix) for comparisons. REPLY = normalized.
norm_ip() {
  local a=${1,,}
  if [[ $a == *:* ]]; then
    _v6_expand "$a" || return 1
    _v6_compress
  else
    _v4_int "$a" || return 1
    _v4_str "$REPLY"
  fi
}

_parse_v4() {
  local a=$1 p=${2:-32} quiet=$3 n hm why="" ip
  _v4_int "$a" || { PARSE_ERR="invalid IPv4 address '$a'"; return 1; }
  n=$REPLY
  (( p <= 32 )) || { PARSE_ERR="IPv4 prefix must be 0-32 (got /$p)"; return 1; }
  _v4_str "$n"; ip=$REPLY
  if   (( n >> 24 == 0 ));      then why="an unspecified ('this network', 0.0.0.0/8)"
  elif (( n >> 24 == 127 ));    then why="a loopback"
  elif (( n >> 16 == 0xA9FE )); then why="a link-local"
  elif (( n >> 28 == 14 ));     then why="a multicast"
  elif (( n >> 28 == 15 ));     then why="a reserved"
  fi
  if [[ -n $why ]]; then PARSE_ERR="$ip is $why address"; return 1; fi
  if (( p <= 30 )); then
    hm=$(( (1 << (32 - p)) - 1 ))
    if (( (n & hm) == 0 )); then PARSE_ERR="$ip is the network address of $ip/$p"; return 1; fi
    if (( (n & hm) == hm )); then PARSE_ERR="$ip is the broadcast address of its /$p network"; return 1; fi
  fi
  if (( n >> 24 == 10 || n >> 20 == 0xAC1 || n >> 16 == 0xC0A8 || n >> 22 == 401 )); then
    _pwarn "$quiet" "$ip is a private address, not a public Floating IP"
  elif (( n >> 8 == 0xC00000 || n >> 8 == 0xC00002 || n >> 17 == 0x6309 || n >> 8 == 0xC63364 || n >> 8 == 0xCB0071 )); then
    _pwarn "$quiet" "$ip is a special-purpose/documentation address (not globally routable)"
  fi
  (( p == 32 )) || _pwarn "$quiet" "prefix /$p differs from the Hetzner default /32 for IPv4 Floating IPs"
  IP_ADDR=$ip IP_PREFIX=$p
}

_parse_v6() {
  local a=$1 p=${2:-64} quiet=$3 i g0 start hb lowzero=1 allzero=1 hostzero=1 why="" orig
  _v6_expand "$a" || { PARSE_ERR="invalid IPv6 address '$a'"; return 1; }
  (( p <= 128 )) || { PARSE_ERR="IPv6 prefix must be 0-128 (got /$p)"; return 1; }
  g0=${V6_G[0]}
  for i in 0 1 2 3 4; do (( V6_G[i] == 0 )) || lowzero=0; done
  for i in 0 1 2 3 4 5 6 7; do (( V6_G[i] == 0 )) || allzero=0; done
  _v6_compress; orig=$REPLY
  if (( allzero )); then why="an unspecified"
  elif (( lowzero && V6_G[5] == 0 && V6_G[6] == 0 && V6_G[7] == 1 )); then why="a loopback"
  elif (( g0 >> 8 == 0xff )); then why="a multicast"
  elif (( (g0 & 0xffc0) == 0xfe80 )); then why="a link-local"
  elif (( lowzero && V6_G[5] == 0xffff )); then why="an IPv4-mapped"
  elif (( (g0 & 0xffc0) == 0xfec0 )); then why="a deprecated site-local (reserved)"
  elif (( (g0 & 0xfe00) != 0xfc00 && (g0 & 0xe000) != 0x2000 )); then why="a reserved"
  fi
  if [[ -n $why ]]; then PARSE_ERR="$orig is $why address"; return 1; fi
  if (( p < 128 )); then
    for (( i = 0; i < 8; i++ )); do
      start=$(( i * 16 ))
      if (( start >= p )); then
        (( V6_G[i] == 0 )) || hostzero=0
      elif (( start + 16 > p )); then
        hb=$(( start + 16 - p ))
        (( (V6_G[i] & ((1 << hb) - 1)) == 0 )) || hostzero=0
      fi
    done
    if (( hostzero )); then
      V6_G[7]=$(( V6_G[7] + 1 ))
      _v6_compress
      _pwarn "$quiet" "$orig/$p is a network address; using its first host $REPLY/$p"
    fi
  fi
  _v6_compress
  IP_ADDR=$REPLY IP_PREFIX=$p
  if (( (g0 & 0xfe00) == 0xfc00 )); then
    _pwarn "$quiet" "$IP_ADDR is a unique-local (private) address, not a public Floating IP"
  elif (( g0 == 0x2001 && (V6_G[1] == 0xdb8 || V6_G[1] < 0x200) )); then
    _pwarn "$quiet" "$IP_ADDR is a special-purpose/documentation address (not globally routable)"
  fi
  (( p == 64 )) || _pwarn "$quiet" "prefix /$p differs from the Hetzner default /64 for IPv6 Floating IPs"
}

# parse_ip INPUT [PREFIX] [quiet] → IP_ADDR IP_PREFIX, or PARSE_ERR + return 1.
parse_ip() {
  local raw=$1 popt=${2:-} quiet=${3:-} addr pfx=""
  IP_ADDR="" IP_PREFIX="" PARSE_ERR=""
  raw=${raw//[[:space:]]/}
  raw=${raw,,}
  if [[ -z $raw ]]; then PARSE_ERR="empty IP address"; return 1; fi
  if [[ $raw == *%* ]]; then PARSE_ERR="zone indexes (like %eth0) are not allowed: '$1'"; return 1; fi
  addr=${raw%%/*}
  if [[ $raw == */* ]]; then
    pfx=${raw#*/}
    [[ $pfx =~ ^[0-9]{1,3}$ ]] || { PARSE_ERR="invalid prefix in '$1'"; return 1; }
  fi
  if [[ -n $popt ]]; then
    [[ $popt =~ ^[0-9]{1,3}$ ]] || { PARSE_ERR="invalid prefix '$popt'"; return 1; }
    if [[ -n $pfx ]] && (( 10#$pfx != 10#$popt )); then
      PARSE_ERR="prefix conflict: '$1' vs --prefix $popt"; return 1
    fi
    pfx=$popt
  fi
  if [[ -n $pfx ]]; then pfx=$(( 10#$pfx )); fi
  if [[ $addr == *:* ]]; then _parse_v6 "$addr" "$pfx" "$quiet"; else _parse_v4 "$addr" "$pfx" "$quiet"; fi
}

valid_label() {
  LABEL_ERR=""
  if (( ${#1} > 64 )); then LABEL_ERR="label is longer than 64 characters"
  elif [[ $1 == *'|'* ]]; then LABEL_ERR="label must not contain '|'"
  elif [[ $1 == *[[:cntrl:]]* ]]; then LABEL_ERR="label must not contain control characters"
  fi
  [[ -z $LABEL_ERR ]]
}

iface_exists() { ip link show dev "$1" >/dev/null 2>&1; }

iface_ok() {
  IFACE_ERR=""
  if ! [[ $1 =~ ^[A-Za-z0-9_.:-]{1,15}$ ]]; then IFACE_ERR="invalid interface name '$1'"
  elif ! iface_exists "$1"; then IFACE_ERR="interface '$1' does not exist on this host (see 'ip link')"
  fi
  [[ -z $IFACE_ERR ]]
}

check_iface() { iface_ok "$1" || die "$IFACE_ERR"; }

default_iface() {
  local dev
  dev=$(ip route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}') || true
  [[ -n $dev ]] || dev=$(ip -6 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}') || true
  printf '%s\n' "${dev:-eth0}"
}

# ------------------------------------------------------------ live state ----

# LIVE_STATE["iface|ip|prefix"] = up|tentative|dadfailed ; LIVE_IP[ip] = "iface/prefix ..."
live_load() {
  local ifc addr p st
  LIVE_STATE=() LIVE_IP=()
  while IFS='|' read -r ifc addr p st; do
    norm_ip "$addr" || continue
    LIVE_STATE["$ifc|$REPLY|$p"]=$st
    LIVE_IP["$REPLY"]+="$ifc/$p "
  done < <(ip -o addr show 2>/dev/null | awk '
    $3 == "inet" || $3 == "inet6" {
      ifc = $2; sub(/@.*/, "", ifc); n = split($4, a, "/"); st = "up"
      for (i = 5; i <= NF; i++) {
        f = $i; sub(/\\$/, "", f)   # -o joins lines with "\", which can stick to the last flag
        if (f == "dadfailed") st = "dadfailed"
        else if (f == "tentative" && st != "dadfailed") st = "tentative"
      }
      print ifc "|" a[1] "|" (n > 1 ? a[2] : "") "|" st
    }')
}

live_state() { REPLY=${LIVE_STATE["$3|$1|$2"]:-missing}; }

# --------------------------------------------------------- netplan scan ----

# Minimal netplan YAML reader. Prints "D|device", "A|device|address" and finally
# "X|1" if the file holds anything besides network/version/renderer/ethernets/<if>/addresses.
# shortcut: block/flow lists, quoted and dict-form addresses only; no anchors or multi-line flow lists.
read -r -d '' SCAN_AWK <<'AWK' || true
function ind(s) { match(s, /^ */); return RLENGTH }
function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
function unq(s) {
  s = trim(s)
  if (s ~ /^".*"$/ || s ~ /^'.*'$/) s = substr(s, 2, length(s) - 2)
  return s
}
function item(s,   q, p) {
  s = trim(s)
  if (s ~ /^["']/) { q = substr(s, 1, 1); s = substr(s, 2); p = index(s, q); if (p) s = substr(s, 1, p - 1) }
  else sub(/:([ \t].*)?$/, "", s)
  s = trim(s)
  if (s != "") print "A|" adev "|" s
}
BEGIN { depth = 0; inaddr = 0; other = 0
        DT = "^(ethernets|bonds|bridges|vlans|wifis|tunnels|modems|vrfs|dummy-devices|virtual-ethernets|nm-devices)$" }
{
  line = $0; sub(/\r$/, "", line)
  if (line ~ /^[ \t]*(#.*)?$/) next
  sub(/[ \t]+#.*$/, "", line)
  i = ind(line); s = substr(line, i + 1)
  if (inaddr) {
    if (i >= aind && s ~ /^-( |$)/) { item(substr(s, 2)); next }
    if (i > aind) next
    inaddr = 0
  }
  while (depth > 0 && kind[depth] >= i) depth--
  if (match(s, /^("[^"]*"|'[^']*'|[^ "'#:-][^:]*):([ \t]|$)/)) {
    k = substr(s, 1, RLENGTH); sub(/:[ \t]*$/, "", k); k = unq(k)
    rest = trim(substr(s, RLENGTH + 1))
    depth++; keys[depth] = k; kind[depth] = i
    if (depth >= 2 && keys[depth - 1] ~ DT) print "D|" k
    if (!(depth == 1 && k == "network") &&
        !(depth == 2 && (k == "version" || k == "renderer" || k == "ethernets")) &&
        !(depth == 3 && keys[2] == "ethernets") &&
        !(depth == 4 && k == "addresses" && keys[2] == "ethernets")) other = 1
    if (k == "addresses" && depth >= 3 && keys[depth - 2] ~ DT) {
      adev = keys[depth - 1]
      if (rest == "") { inaddr = 1; aind = i }
      else if (rest ~ /^\[/) {
        gsub(/^\[|\][ \t]*$/, "", rest); n = split(rest, parts, ",")
        for (j = 1; j <= n; j++) item(parts[j])
      } else other = 1
    }
  } else other = 1
}
END { print "X|" other }
AWK

# Fill OTHER_ADDR ("ip|file|device") and OTHER_DEVS[device]=file from every netplan
# file except ours (and except $1, if given).
scan_other_netplan() {
  local dir f t dev a
  OTHER_ADDR=() OTHER_DEVS=()
  for dir in "${NETPLAN_DIRS[@]}"; do
    for f in "$dir"/*.yaml; do
      [[ -f $f ]] || continue
      if same_file "$f" "$NETPLAN_FILE"; then continue; fi
      if [[ -n ${1:-} ]] && same_file "$f" "$1"; then continue; fi
      while IFS='|' read -r t dev a; do
        case $t in
          D) OTHER_DEVS["$dev"]=$f ;;
          A) if norm_ip "${a%%/*}"; then OTHER_ADDR+=("$REPLY|$f|$dev"); fi ;;
        esac
      done < <(awk "$SCAN_AWK" "$f" 2>/dev/null)
    done
  done
}

# True if IP is in another netplan file (after scan_other_netplan); REPLY = that file.
in_other_netplan() {
  local e
  for e in "${OTHER_ADDR[@]}"; do
    if [[ ${e%%|*} == "$1" ]]; then e=${e#*|}; REPLY=${e%%|*}; return 0; fi
  done
  return 1
}

# dup_check IP [SKIP_DB_INDEX] [OWN_IFACE] → 0 if free, else 1 with DUP_MSG.
dup_check() {
  local ip=$1 skip=${2:--1} own_if=${3:-} i e a f dev l
  local -a lives=()
  for i in "${!DB_IP[@]}"; do
    if (( i != skip )) && [[ ${DB_IP[i]} == "$ip" ]]; then
      DUP_MSG="$ip is already managed by float (${DB_IP[i]}/${DB_PFX[i]} on ${DB_IF[i]})"
      return 1
    fi
  done
  for e in "${OTHER_ADDR[@]}"; do
    IFS='|' read -r a f dev <<< "$e"
    if [[ $a == "$ip" ]]; then
      DUP_MSG="$ip is already configured in $f (interface $dev). To let float manage it, run: float import $f"
      return 1
    fi
  done
  read -r -a lives <<< "${LIVE_IP[$ip]:-}"
  for l in "${lives[@]}"; do
    if [[ -n $own_if && ${l%/*} == "$own_if" ]]; then continue; fi
    DUP_MSG="$ip is already live on interface ${l%/*} (/${l#*/}) but not managed by float"
    return 1
  done
  return 0
}

# ------------------------------------------------------------- database ----

ensure_state() {
  mkdir -p -- "$STATE_DIR" "$BACKUP_DIR" "$(dirname -- "$NETPLAN_FILE")"
  chmod 700 "$STATE_DIR" "$BACKUP_DIR"
  if [[ ! -f $DB_FILE ]]; then : > "$DB_FILE"; chmod 600 "$DB_FILE"; fi
}

db_load() {
  local ip p ifc l c u
  DB_IP=() DB_PFX=() DB_IF=() DB_LBL=() DB_CR=() DB_UP=()
  [[ -f $DB_FILE ]] || return 0
  while IFS='|' read -r ip p ifc l c u || [[ -n $ip ]]; do
    if [[ -z $ip || $ip == \#* ]]; then continue; fi
    DB_IP+=("$ip") DB_PFX+=("$p") DB_IF+=("$ifc") DB_LBL+=("$l") DB_CR+=("$c") DB_UP+=("$u")
  done < "$DB_FILE"
}

db_dump() {
  local i
  : > "$1"
  for i in "${!DB_IP[@]}"; do
    printf '%s|%s|%s|%s|%s|%s\n' "${DB_IP[i]}" "${DB_PFX[i]}" "${DB_IF[i]}" "${DB_LBL[i]}" "${DB_CR[i]}" "${DB_UP[i]}" >> "$1"
  done
}

db_index() {
  local i
  for i in "${!DB_IP[@]}"; do
    if [[ ${DB_IP[i]} == "$1" ]]; then REPLY=$i; return 0; fi
  done
  return 1
}

# "ip|prefix|iface" per record of DB file $1.
db_triples() {
  [[ -f $1 ]] || return 0
  awk -F'|' 'NF >= 3 && $1 != "" && $1 !~ /^#/ { print $1 "|" $2 "|" $3 }' "$1"
}

# Resolve a user-given IP to a DB index (REPLY) or die.
resolve_ip() {
  if norm_ip "${1%%/*}" && db_index "$REPLY"; then return 0; fi
  if parse_ip "$1" "" quiet && db_index "$IP_ADDR"; then return 0; fi
  die "$1 is not managed by float (see 'float list')"
}

# --------------------------------------------------------------- render ----

# Deterministic netplan YAML for DB file $1 (prints nothing if it has no records).
render_yaml() {
  local f=$1 ip p ifc l fam q w=0 cur=""
  local -a rows=()
  [[ -f $f ]] || return 0
  while IFS='|' read -r ip p ifc l _; do
    if [[ -z $ip || $ip == \#* ]]; then continue; fi
    fam=4; if [[ $ip == *:* ]]; then fam=6; fi
    rows+=("$ifc|$fam|$ip|$p|$l")
    q="\"$ip/$p\""
    if (( ${#q} > w )); then w=${#q}; fi
  done < "$f"
  (( ${#rows[@]} )) || return 0
  printf '%s\n' "$HEADER" "network:" "  version: 2" "  ethernets:"
  while IFS='|' read -r ifc fam ip p l; do
    if [[ $ifc != "$cur" ]]; then printf '    %s:\n      addresses:\n' "$ifc"; cur=$ifc; fi
    q="\"$ip/$p\""
    if [[ -n $l ]]; then printf '        - %-*s  # %s\n' "$w" "$q" "$l"; else printf '        - %s\n' "$q"; fi
  done < <(printf '%s\n' "${rows[@]}" | LC_ALL=C sort -t'|' -k1,1 -k2,2 -k3,3)
}

has_header() {
  local first=""
  [[ -f $1 ]] || return 1
  IFS= read -r first < "$1" || true
  [[ $first == "$HEADER" ]]
}

yaml_matches_db() {
  mktmp
  render_yaml "$DB_FILE" > "$REPLY"
  same_content "$REPLY" "$NETPLAN_FILE"
}

# ------------------------------------------------------ backups/commit ----

backup_create() {
  local ts id n=1 d
  local -a all
  ts=$(date -u +%Y%m%d-%H%M%S)
  while :; do
    printf -v id '%s-%02d' "$ts" "$n"
    [[ -e $BACKUP_DIR/$id ]] || break
    n=$(( n + 1 ))
  done
  d=$BACKUP_DIR/$id
  mkdir -p -- "$d"
  if [[ -f $DB_FILE ]]; then cp -p -- "$DB_FILE" "$d/floating-ips.db"; fi
  if [[ -f $NETPLAN_FILE ]]; then cp -p -- "$NETPLAN_FILE" "$d/netplan.yaml"; fi
  printf '%s\n' "$1" > "$d/description"
  all=("$BACKUP_DIR"/*/)
  while (( ${#all[@]} > MAX_BACKUPS )); do
    rm -rf -- "${all[0]}"
    all=("${all[@]:1}")
  done
  REPLY=$id
}

restore_backup() {
  local d=$BACKUP_DIR/$1
  if [[ -f $d/floating-ips.db ]]; then install_file "$d/floating-ips.db" "$DB_FILE"; else : > "$DB_FILE"; fi
  if [[ -f $d/netplan.yaml ]]; then install_file "$d/netplan.yaml" "$NETPLAN_FILE"; else rm -f -- "$NETPLAN_FILE"; fi
}

# Restore backup $1, run the caller's undo hook, then re-run netplan ($2 = generate|apply).
roll_back() {
  restore_backup "$1"
  undo_import_rename
  if ! netplan "$2" >/dev/null 2>&1; then warn "'netplan $2' with the restored configuration failed too"; fi
}

# Refuse to overwrite a netplan file float does not own, or one edited by hand.
# Mode "apply" only requires the header (apply exists to discard drift).
guard_managed() {
  [[ -e $NETPLAN_FILE ]] || return 0
  if (( OPT_FORCE )); then return 0; fi
  if ! has_header "$NETPLAN_FILE"; then
    die "$NETPLAN_FILE exists but was not created by float. Run 'float import' to adopt its addresses, or re-run with --force to overwrite it."
  fi
  if [[ ${1:-} != apply ]] && ! yaml_matches_db; then
    die "$NETPLAN_FILE was edited manually (it no longer matches float's database). Run 'float import' to adopt the changes, 'float apply' to discard them, or re-run with --force."
  fi
}

# commit NEW_DB_FILE DESCRIPTION [apply] — the only path that changes state.
commit() {
  local newdb=$1 desc=$2 bid newyaml out rc t addr p ifc readd=0
  local -a old=() new=()
  guard_managed "${3:-}"
  mapfile -t old < <(db_triples "$DB_FILE")
  mapfile -t new < <(db_triples "$newdb")
  mktmp; newyaml=$REPLY
  render_yaml "$newdb" > "$newyaml"

  backup_create "$desc"; bid=$REPLY
  install_file "$newdb" "$DB_FILE"
  if [[ -s $newyaml ]]; then install_file "$newyaml" "$NETPLAN_FILE"; else rm -f -- "$NETPLAN_FILE"; fi

  if ! out=$(netplan generate 2>&1); then
    err "'netplan generate' failed:"
    printf '%s\n' "$out" >&2
    roll_back "$bid" generate
    die "Nothing was changed (restored backup $bid)."
  fi
  if (( OPT_NO_APPLY )); then
    ok "Configuration saved and validated, but not applied. Run 'float apply' to activate it."
    return 0
  fi

  if [[ -n $OPT_TRY ]]; then
    info "Running 'netplan try' (timeout ${OPT_TRY}s)..."
    rc=0; netplan try --timeout "$OPT_TRY" || rc=$?
    if ! same_content "$newyaml" "$NETPLAN_FILE"; then
      restore_backup "$bid"
      undo_import_rename
      die "netplan reverted the configuration; float's database was restored to match (backup $bid)."
    fi
    if (( rc != 0 )); then
      roll_back "$bid" apply
      die "'netplan try' failed (exit $rc); the previous configuration was restored (backup $bid)."
    fi
  elif ! out=$(netplan apply 2>&1); then
    err "'netplan apply' failed:"
    printf '%s\n' "$out" >&2
    roll_back "$bid" apply
    die "The previous configuration was restored (backup $bid)."
  fi
  ok "Configuration applied."

  # netplan apply usually leaves removed addresses on the interface: delete them.
  live_load
  scan_other_netplan
  for t in "${old[@]}"; do
    if in_list "$t" "${new[@]}"; then continue; fi
    IFS='|' read -r addr p ifc <<< "$t"
    [[ -n ${LIVE_STATE["$ifc|$addr|$p"]:-} ]] || continue
    # Another netplan file still configures it: leave it alone.
    if in_other_netplan "$addr"; then
      info "Kept $addr/$p on $ifc: it is still configured in $REPLY"
      continue
    fi
    if ip addr del "$addr/$p" dev "$ifc" 2>/dev/null; then
      info "Removed stale address $addr/$p from $ifc"
      if printf '%s\n' "${new[@]}" | grep -q "^$addr|"; then readd=1; fi
    else
      warn "could not remove stale address $addr/$p from $ifc"
    fi
  done
  if (( readd )) && ! netplan apply >/dev/null 2>&1; then warn "'netplan apply' after cleanup failed"; fi
  verify_live "$DB_FILE"
}

in_list() {
  local x=$1 e
  shift
  for e in "$@"; do [[ $e == "$x" ]] && return 0; done
  return 1
}

verify_live() {
  local t addr p ifc deadline
  local -a want=() missing=()
  mapfile -t want < <(db_triples "$1")
  (( ${#want[@]} )) || return 0
  deadline=$(( SECONDS + VERIFY_TIMEOUT ))
  while :; do
    live_load
    missing=()
    for t in "${want[@]}"; do
      IFS='|' read -r addr p ifc <<< "$t"
      [[ -n ${LIVE_STATE["$ifc|$addr|$p"]:-} ]] || missing+=("$addr/$p on $ifc")
    done
    if (( ${#missing[@]} == 0 )); then ok "Verified: ${#want[@]} address(es) present."; return 0; fi
    (( SECONDS < deadline )) || break
    sleep 1
  done
  warn "not present after ${VERIFY_TIMEOUT}s: ${missing[*]}"
}

take_lock() {
  if (( LOCK_HELD )); then return 0; fi
  mkdir -p -- "$(dirname -- "$LOCK_FILE")"
  exec 9>>"$LOCK_FILE"
  flock -w 15 9 || die "Another float process is running (lock: $LOCK_FILE)."
  LOCK_HELD=1
}

# ----------------------------------------------------------------- test ----

res() {
  local c=$C_G
  case $1 in WARN) c=$C_Y ;; FAIL) c=$C_R ;; esac
  printf '  %s%-4s%s  %-8s %s\n' "$c" "$1" "$C_0" "$2" "$3"
}

# test_one IP PREFIX IFACE → 0 if nothing FAILed.
test_one() {
  local ip=$1 p=$2 ifc=$3 st rc=0 present=0 netfail=0 deadline t ok_t="" out url
  local -a targets
  printf '%s%s▶ Testing%s %s%s/%s%s on %s%s%s\n' "$C_B" "$C_C" "$C_0" "$C_B" "$ip" "$p" "$C_0" "$C_BL" "$ifc" "$C_0"
  deadline=$(( SECONDS + DAD_TIMEOUT ))
  while :; do
    live_load; live_state "$ip" "$p" "$ifc"; st=$REPLY
    if [[ $st == tentative ]] && (( SECONDS < deadline )); then sleep 1; continue; fi
    break
  done
  case $st in
    up) res PASS address "configured on $ifc as $ip/$p"; present=1 ;;
    tentative) res WARN address "still tentative after ${DAD_TIMEOUT}s (IPv6 duplicate address detection not finished)"; present=1 ;;
    dadfailed) res FAIL address "duplicate address detection failed: another host already uses $ip"; rc=1 ;;
    *)
      if [[ -n ${LIVE_IP[$ip]:-} ]]; then
        res FAIL address "present as ${LIVE_IP[$ip]% }, expected $ifc/$p (run 'float apply')"
      else
        res FAIL address "not present on $ifc (run 'float apply')"
      fi
      rc=1 ;;
  esac
  if (( ! present )); then
    res WARN ping "skipped (address not present)"
    res WARN egress "skipped (address not present)"
    return "$rc"
  fi

  if [[ $ip == *:* ]]; then targets=(2606:4700:4700::1111 2001:4860:4860::8888); url=https://api6.ipify.org
  else targets=(1.1.1.1 8.8.8.8); url=https://api.ipify.org; fi

  if have ping; then
    for t in "${targets[@]}"; do
      if ping -c 3 -W 2 -I "$ip" "$t" >/dev/null 2>&1; then ok_t=$t; break; fi
    done
    if [[ -n $ok_t ]]; then res PASS ping "reply from $ok_t using source $ip"
    else res FAIL ping "no reply from ${targets[*]} using source $ip"; netfail=1; rc=1; fi
  else
    res WARN ping "ping is not installed; skipped"
  fi

  if have curl; then
    out=$(curl -s -m 8 --interface "$ip" "$url" 2>/dev/null) || out=""
    out=${out//[[:space:]]/}
    if [[ -z $out ]]; then
      res FAIL egress "no answer from $url using source $ip"; netfail=1; rc=1
    elif norm_ip "$out" && [[ $REPLY == "$ip" ]]; then
      res PASS egress "public egress address is $ip"
    else
      res FAIL egress "$url saw ${out:0:45}, expected $ip"; netfail=1; rc=1
    fi
  else
    res WARN egress "curl is not installed; skipped"
  fi

  if (( netfail )); then
    printf '  %s%s%s\n' "$C_Y" "The IP is configured on the server but traffic isn't flowing. Make sure this Floating IP is assigned to this server in Hetzner Cloud Console (Floating IPs → Assign), and check firewall rules." "$C_0"
  fi
  return "$rc"
}

# ------------------------------------------------------------- commands ----

cmd_add() {
  local iface=$OPT_IFACE label=$OPT_LABEL now a desc=""
  local -A seen=()
  local -a added=()
  (( $# )) || die "Usage: float add <IP>... [--iface IF] [--label TEXT] [--prefix N] [--no-test]"
  take_lock; ensure_state; db_load
  guard_managed
  [[ -n $iface ]] || iface=$(default_iface)
  check_iface "$iface"
  valid_label "$label" || die "$LABEL_ERR"
  scan_other_netplan; live_load
  [[ -n ${OTHER_DEVS[$iface]:-} ]] || warn "no other netplan file defines interface '$iface'; netplan may not merge this config with your main network config."
  now=$(utc_now)
  for a in "$@"; do
    parse_ip "$a" "$OPT_PREFIX" || die "$PARSE_ERR"
    [[ -z ${seen[$IP_ADDR]:-} ]] || die "$IP_ADDR is given more than once in this command"
    seen[$IP_ADDR]=1
    dup_check "$IP_ADDR" || die "$DUP_MSG"
    DB_IP+=("$IP_ADDR") DB_PFX+=("$IP_PREFIX") DB_IF+=("$iface") DB_LBL+=("$label") DB_CR+=("$now") DB_UP+=("$now")
    added+=("$IP_ADDR|$IP_PREFIX|$iface")
    desc+=" $IP_ADDR/$IP_PREFIX"
  done
  mktmp; db_dump "$REPLY"
  commit "$REPLY" "add$desc"
  ok "Added${desc} on $iface."
  if (( OPT_NO_APPLY || OPT_NO_TEST )); then return 0; fi
  for a in "${added[@]}"; do
    IFS='|' read -r IP_ADDR IP_PREFIX iface <<< "$a"
    test_one "$IP_ADDR" "$IP_PREFIX" "$iface" || true
  done
}

json_str() { local s=${1//\\/\\\\}; printf '"%s"' "${s//\"/\\\"}"; }

cmd_list() {
  local i n st sep="" wi=2 wf=5 wl=5 c
  db_load; live_load
  n=${#DB_IP[@]}
  if (( OPT_JSON )); then
    printf '['
    for i in "${!DB_IP[@]}"; do
      live_state "${DB_IP[i]}" "${DB_PFX[i]}" "${DB_IF[i]}"
      printf '%s\n  {"ip": %s, "prefix": %d, "iface": %s, "label": %s, "live": %s, "created": %s, "updated": %s}' \
        "$sep" "$(json_str "${DB_IP[i]}")" "$(( 10#${DB_PFX[i]} ))" "$(json_str "${DB_IF[i]}")" \
        "$(json_str "${DB_LBL[i]}")" "$(json_str "$REPLY")" "$(json_str "${DB_CR[i]}")" "$(json_str "${DB_UP[i]}")"
      sep=","
    done
    if (( n )); then printf '\n]\n'; else printf ']\n'; fi
    return 0
  fi
  if (( n == 0 )); then info "No floating IPs configured. Add one with: float add <IP>"; return 0; fi
  for i in "${!DB_IP[@]}"; do
    if (( ${#DB_IP[i]} > wi )); then wi=${#DB_IP[i]}; fi
    if (( ${#DB_IF[i]} > wf )); then wf=${#DB_IF[i]}; fi
    if (( ${#DB_LBL[i]} > wl )); then wl=${#DB_LBL[i]}; fi
  done
  printf '%s%s%3s  %-*s  %-6s  %-*s  %-11s  %-*s  %s%s\n' "$C_B" "$C_C" "#" "$wi" IP PREFIX "$wf" IFACE LIVE "$wl" LABEL CREATED "$C_0"
  for i in "${!DB_IP[@]}"; do
    live_state "${DB_IP[i]}" "${DB_PFX[i]}" "${DB_IF[i]}"; st=$REPLY
    c=$C_R; if [[ $st == up ]]; then c=$C_G; elif [[ $st == tentative ]]; then c=$C_Y; fi
    printf '%s%3s%s  %s%-*s%s  %s%-6s%s  %s%-*s%s  %s● %-9s%s  %s%-*s%s  %s%s%s\n' \
      "$C_D" "$(( i + 1 ))" "$C_0" "$C_B" "$wi" "${DB_IP[i]}" "$C_0" "$C_D" "/${DB_PFX[i]}" "$C_0" \
      "$C_BL" "$wf" "${DB_IF[i]}" "$C_0" "$c" "$st" "$C_0" "$C_M" "$wl" "${DB_LBL[i]:--}" "$C_0" \
      "$C_D" "$(fmt_time "${DB_CR[i]}")" "$C_0"
  done
}

fmt_time() { local t=${1/T/ }; printf '%s' "${t%:??Z} UTC"; }

cmd_show() {
  local i st yl fam=IPv4
  (( $# == 1 )) || die "Usage: float show <IP>"
  db_load; resolve_ip "$1"; i=$REPLY
  if [[ ${DB_IP[i]} == *:* ]]; then fam=IPv6; fi
  live_load; live_state "${DB_IP[i]}" "${DB_PFX[i]}" "${DB_IF[i]}"; st=$REPLY
  yl="- \"${DB_IP[i]}/${DB_PFX[i]}\""
  if [[ -n ${DB_LBL[i]} ]]; then yl+="  # ${DB_LBL[i]}"; fi
  if (( OPT_JSON )); then
    printf '{"ip": %s, "prefix": %d, "family": %s, "iface": %s, "label": %s, "live": %s, "live_on": %s, "created": %s, "updated": %s, "yaml": %s}\n' \
      "$(json_str "${DB_IP[i]}")" "$(( 10#${DB_PFX[i]} ))" "$(json_str "$fam")" \
      "$(json_str "${DB_IF[i]}")" "$(json_str "${DB_LBL[i]}")" "$(json_str "$st")" "$(json_str "${LIVE_IP[${DB_IP[i]}]:-}")" \
      "$(json_str "${DB_CR[i]}")" "$(json_str "${DB_UP[i]}")" "$(json_str "$yl")"
    return 0
  fi
  local c=$C_R
  if [[ $st == up ]]; then c=$C_G; elif [[ $st == tentative ]]; then c=$C_Y; fi
  kv() { printf '%s%-10s%s %s\n' "$C_C" "$1" "$C_0" "$2"; }
  kv "IP:" "$C_B${DB_IP[i]}$C_0"
  kv "Prefix:" "/${DB_PFX[i]}"
  kv "Interface:" "$C_BL${DB_IF[i]}$C_0"
  kv "Label:" "$C_M${DB_LBL[i]:--}$C_0"
  kv "Created:" "$(fmt_time "${DB_CR[i]}")"
  kv "Updated:" "$(fmt_time "${DB_UP[i]}")"
  kv "Live:" "$c● $st$C_0"
  kv "Live on:" "${LIVE_IP[${DB_IP[i]}]:-nowhere}"
  kv "YAML:" "$C_D$yl$C_0"
  kv "File:" "$NETPLAN_FILE"
}

cmd_update() {
  local i old_ip old_p old_if old_l nip np nif nl popt=$OPT_PREFIX own_if="" same=0
  (( $# == 1 )) || die "Usage: float update <IP> [--ip NEW] [--prefix N] [--iface IF] [--label TEXT]"
  take_lock; ensure_state; db_load
  resolve_ip "$1"; i=$REPLY
  old_ip=${DB_IP[i]} old_p=${DB_PFX[i]} old_if=${DB_IF[i]} old_l=${DB_LBL[i]}
  nip=$old_ip np=$old_p nif=$old_if nl=$old_l
  if [[ -n $OPT_IP ]]; then
    if [[ $OPT_IP == *:* && $old_ip == *:* ]] || [[ $OPT_IP != *:* && $old_ip != *:* ]]; then same=1; fi
    # Keep the current prefix when the new IP has none and is the same family.
    if [[ -z $popt && $OPT_IP != */* ]] && (( same )); then popt=$old_p; fi
    parse_ip "$OPT_IP" "$popt" || die "$PARSE_ERR"
    nip=$IP_ADDR np=$IP_PREFIX
  elif [[ -n $popt ]]; then
    parse_ip "$old_ip" "$popt" || die "$PARSE_ERR"
    nip=$IP_ADDR np=$IP_PREFIX
  fi
  if [[ -n $OPT_IFACE ]]; then check_iface "$OPT_IFACE"; nif=$OPT_IFACE; fi
  if (( LABEL_SET )); then valid_label "$OPT_LABEL" || die "$LABEL_ERR"; nl=$OPT_LABEL; fi
  if [[ $nip == "$old_ip" && $np == "$old_p" && $nif == "$old_if" && $nl == "$old_l" ]]; then
    info "Nothing to change for $old_ip."
    return 0
  fi
  guard_managed
  if [[ $nip != "$old_ip" || $nif != "$old_if" ]]; then
    scan_other_netplan; live_load
    if [[ $nip == "$old_ip" ]]; then own_if=$old_if; fi
    dup_check "$nip" "$i" "$own_if" || die "$DUP_MSG"
  fi
  DB_IP[i]=$nip DB_PFX[i]=$np DB_IF[i]=$nif DB_LBL[i]=$nl DB_UP[i]=$(utc_now)
  mktmp; db_dump "$REPLY"
  commit "$REPLY" "update $old_ip/$old_p on $old_if"
  ok "Updated $old_ip/$old_p ($old_if) → $nip/$np ($nif)${nl:+, label \"$nl\"}."
  if [[ $nip != "$old_ip" || $np != "$old_p" || $nif != "$old_if" ]] && (( ! OPT_NO_APPLY && ! OPT_NO_TEST )); then
    test_one "$nip" "$np" "$nif" || true
  fi
}

cmd_delete() {
  local a i desc=""
  local -A del=()
  (( $# )) || die "Usage: float delete <IP>... [-y]"
  take_lock; ensure_state; db_load
  for a in "$@"; do resolve_ip "$a"; del[$REPLY]=1; done
  for i in "${!del[@]}"; do desc+=" ${DB_IP[i]}/${DB_PFX[i]}"; done
  guard_managed
  if ! confirm "Delete${desc}?"; then info "Aborted."; return 0; fi
  for i in "${!del[@]}"; do
    unset 'DB_IP[i]' 'DB_PFX[i]' 'DB_IF[i]' 'DB_LBL[i]' 'DB_CR[i]' 'DB_UP[i]'
  done
  mktmp; db_dump "$REPLY"
  commit "$REPLY" "delete$desc"
  ok "Deleted${desc}."
}

cmd_test() {
  local a i rc=0
  local -a idx=()
  db_load
  if (( $# )); then
    for a in "$@"; do resolve_ip "$a"; idx+=("$REPLY"); done
  else
    idx=("${!DB_IP[@]}")
  fi
  if (( ${#idx[@]} == 0 )); then info "No floating IPs configured."; return 0; fi
  for i in "${idx[@]}"; do
    test_one "${DB_IP[i]}" "${DB_PFX[i]}" "${DB_IF[i]}" || rc=1
  done
  if (( rc )); then err "At least one test failed."; exit 1; fi
  ok "All tests passed."
}

cmd_apply() {
  take_lock; ensure_state; db_load
  if (( ${#DB_IP[@]} == 0 )) && [[ ! -e $NETPLAN_FILE ]]; then
    info "No floating IPs configured; nothing to apply."
    return 0
  fi
  mktmp; db_dump "$REPLY"
  commit "$REPLY" "apply" apply
}

cmd_check() {
  local problems=0 i st out
  chk() {
    case $1 in
      ok) res PASS "$2" "$3" ;;
      warn) res WARN "$2" "$3" ;;
      *) res FAIL "$2" "$3"; problems=$(( problems + 1 )) ;;
    esac
  }
  db_load; live_load; scan_other_netplan
  printf '%s%s▶ float %s health check%s\n' "$C_B" "$C_C" "$FLOAT_VERSION" "$C_0"
  if [[ -f $DB_FILE ]]; then chk ok database "$DB_FILE (${#DB_IP[@]} IPs)"; else chk warn database "$DB_FILE does not exist yet"; fi
  if (( ${#DB_IP[@]} == 0 )); then
    if [[ -e $NETPLAN_FILE ]]; then chk fail yaml "$NETPLAN_FILE exists but the database is empty (run 'float import' or 'float apply')"
    else chk ok yaml "no floating IPs, no netplan file"; fi
  elif [[ ! -f $NETPLAN_FILE ]]; then
    chk fail yaml "$NETPLAN_FILE is missing (run 'float apply')"
  else
    chk ok yaml "$NETPLAN_FILE exists"
    if [[ -n $(find "$NETPLAN_FILE" -maxdepth 0 -perm 600 2>/dev/null) ]]; then chk ok mode "mode 600"
    else chk fail mode "$NETPLAN_FILE should have mode 600 (run 'float apply')"; fi
    if ! has_header "$NETPLAN_FILE"; then chk fail managed "file has no 'Managed by float' header"
    elif yaml_matches_db; then chk ok managed "file matches the database"
    else chk fail managed "file differs from the database (manual edit?) — run 'float import' or 'float apply'"; fi
  fi
  if out=$(netplan generate 2>&1); then chk ok netplan "'netplan generate' passes"
  else chk fail netplan "'netplan generate' failed: ${out//$'\n'/ }"; fi
  for i in "${!DB_IP[@]}"; do
    live_state "${DB_IP[i]}" "${DB_PFX[i]}" "${DB_IF[i]}"; st=$REPLY
    if [[ $st == up ]]; then chk ok live "${DB_IP[i]}/${DB_PFX[i]} is up on ${DB_IF[i]}"
    else chk fail live "${DB_IP[i]}/${DB_PFX[i]} is $st on ${DB_IF[i]}"; fi
    if dup_check "${DB_IP[i]}" "$i" "${DB_IF[i]}"; then :; else chk fail duplicate "$DUP_MSG"; fi
  done
  if (( problems )); then err "$problems problem(s) found."; exit 1; fi
  ok "Everything looks healthy."
}

undo_import_rename() {
  if [[ -n $IMPORT_RENAMED ]]; then
    mv -f -- "${IMPORT_RENAMED#*|}" "${IMPORT_RENAMED%%|*}"
    warn "Restored ${IMPORT_RENAMED%%|*}"
  fi
}

cmd_import() {
  local file=${1:-$NETPLAN_FILE} managed=0 only=1 t dev a e now bak
  local -a found=() rows=()
  local -A seen=()
  [[ -f $file ]] || die "File not found: $file"
  take_lock; ensure_state; db_load
  if same_file "$file" "$NETPLAN_FILE"; then managed=1; fi
  if (( managed )) && has_header "$file" && yaml_matches_db; then
    info "$file is already managed by float and in sync; nothing to import."
    return 0
  fi
  while IFS='|' read -r t dev a; do
    case $t in
      A) found+=("$dev|$a") ;;
      X) if [[ $dev != 0 ]]; then only=0; fi ;;
    esac
  done < <(awk "$SCAN_AWK" "$file")
  scan_other_netplan "$file"
  now=$(utc_now)
  for e in "${found[@]}"; do
    dev=${e%%|*} a=${e#*|}
    if ! parse_ip "$a"; then warn "skipping '$a': $PARSE_ERR"; only=0; continue; fi
    if [[ -n ${seen[$IP_ADDR]:-} ]]; then continue; fi
    seen[$IP_ADDR]=1
    if db_index "$IP_ADDR"; then info "Skipping $IP_ADDR: already managed by float."; continue; fi
    if ! dup_check "$IP_ADDR"; then warn "skipping: $DUP_MSG"; continue; fi
    iface_exists "$dev" || warn "interface '$dev' (for $IP_ADDR) does not exist on this host"
    DB_IP+=("$IP_ADDR") DB_PFX+=("$IP_PREFIX") DB_IF+=("$dev") DB_LBL+=("") DB_CR+=("$now") DB_UP+=("$now")
    rows+=("$IP_ADDR/$IP_PREFIX (interface $dev)")
    info "Importing $IP_ADDR/$IP_PREFIX on $dev"
  done
  if (( ${#rows[@]} == 0 && ! managed )); then info "Nothing new to import from $file."; return 0; fi
  mktmp; db_dump "$REPLY"
  if (( managed )); then
    OPT_FORCE=1
    commit "$REPLY" "import $file"
  elif (( only )); then
    bak="$file.float-imported-$(date -u +%Y%m%d%H%M%S)"
    mv -- "$file" "$bak"
    IMPORT_RENAMED="$file|$bak"
    info "Moved $file to $bak (kept as a backup)."
    commit "$REPLY" "import $file"
  else
    OPT_NO_APPLY=1
    commit "$REPLY" "import $file"
    warn "$file contains other settings, so float did not change it."
    info "To finish, remove these addresses from $file:"
    for e in "${rows[@]}"; do info "  - $e"; done
    info "then run: float apply"
  fi
  ok "Imported ${#rows[@]} address(es)."
}

cmd_backups() {
  local d id n desc
  local -a ds=("$BACKUP_DIR"/*/)
  if (( ${#ds[@]} == 0 )); then info "No backups yet."; return 0; fi
  printf '%s%s%-18s  %4s  %s%s\n' "$C_B" "$C_C" ID IPS "STATE BEFORE" "$C_0"
  for d in "${ds[@]}"; do
    d=${d%/}; id=${d##*/} n=0 desc=""
    if [[ -f $d/floating-ips.db ]]; then n=$(grep -c '^[^#]' "$d/floating-ips.db" || true); fi
    if [[ -f $d/description ]]; then IFS= read -r desc < "$d/description" || true; fi
    printf '%-18s  %4s  %s\n' "$id" "$n" "$desc"
  done
  info "Restore one with: float rollback [ID]   (default: the newest)"
}

cmd_rollback() {
  local id=${1:-} d
  local -a ds
  take_lock; ensure_state
  ds=("$BACKUP_DIR"/*/)
  (( ${#ds[@]} )) || die "No backups available."
  if [[ -z $id ]]; then id=${ds[-1]%/}; id=${id##*/}; fi
  d=$BACKUP_DIR/$id
  [[ $id =~ ^[A-Za-z0-9._-]+$ && -d $d ]] || die "No such backup: $id (see 'float backups')"
  mktmp
  if [[ -f $d/floating-ips.db ]]; then cat -- "$d/floating-ips.db" > "$REPLY"; fi
  db_load
  info "Rolling back to backup $id (the state before: $(head -n1 "$d/description" 2>/dev/null || true))"
  commit "$REPLY" "rollback to $id" apply
  ok "Rolled back to $id. Undo with: float rollback"
}

cmd_purge() {
  local n a=""
  take_lock; ensure_state; db_load
  n=${#DB_IP[@]}
  if (( n == 0 )) && [[ ! -e $NETPLAN_FILE ]]; then info "No floating IPs configured."; return 0; fi
  guard_managed apply
  if (( ! OPT_YES )); then
    [[ -t 0 ]] || die "Not running on a terminal; re-run with -y to confirm."
    if ! confirm "Remove ALL $n floating IP(s) from this server?"; then info "Aborted."; return 0; fi
    read -r -p "This cannot be undone except with 'float rollback'. Type PURGE to confirm: " a || true
    if [[ $a != PURGE ]]; then info "Aborted."; return 0; fi
  fi
  mktmp; : > "$REPLY"
  commit "$REPLY" "purge ($n IPs)" apply
  ok "Removed all floating IPs."
}

# Install a copy of this script to $BIN_PATH. $1=verbose prints "up to date".
self_install() {
  local src=${BASH_SOURCE[0]:-} dir tmp
  if [[ -z $src || ! -f $src ]]; then
    info "Running from a pipe; skipping self-install. Save the script to a file and run: sudo bash float.sh install"
    return 0
  fi
  if [[ -e $BIN_PATH ]] && { same_file "$src" "$BIN_PATH" || cmp -s -- "$src" "$BIN_PATH"; }; then
    if [[ ${1:-} == verbose ]]; then ok "$BIN_PATH is already up to date."; fi
    return 0
  fi
  dir=$(dirname -- "$BIN_PATH")
  mkdir -p -- "$dir"
  tmp=$(mktemp "$dir/.float.XXXXXX")
  TMPFILES+=("$tmp")
  cat -- "$src" > "$tmp"
  chmod 755 "$tmp"
  if (( EUID == 0 )); then chown root:root "$tmp"; fi
  mv -f -- "$tmp" "$BIN_PATH"
  ok "Installed float $FLOAT_VERSION to $BIN_PATH"
}

cmd_uninstall() {
  if [[ -e $BIN_PATH ]]; then rm -f -- "$BIN_PATH"; ok "Removed $BIN_PATH"; else info "$BIN_PATH is not installed."; fi
  [[ -e $STATE_DIR || -e $NETPLAN_FILE ]] || return 0
  if (( OPT_YES )) || { [[ -t 0 ]] && confirm "Also delete float's state ($STATE_DIR) and $NETPLAN_FILE? The floating IPs stay live until the next reboot or 'netplan apply'."; }; then
    [[ -n $STATE_DIR && $STATE_DIR != / ]] || die "Refusing to delete STATE_DIR='$STATE_DIR'"
    rm -rf -- "$STATE_DIR"
    rm -f -- "$NETPLAN_FILE"
    ok "Removed $STATE_DIR and $NETPLAN_FILE"
  else
    info "Kept $STATE_DIR and $NETPLAN_FILE."
  fi
}

# ----------------------------------------------------------------- menu ----

# ask VAR PROMPT [DEFAULT] — EOF cancels the action.
ask() {
  local _a
  local q
  q="$(rl "$C_B$C_C")?$(rl "$C_0") $(rl "$C_B")$2$(rl "$C_0")"
  if [[ -n ${3:-} ]]; then read -r -e -p "$q $(rl "$C_D")[$3]$(rl "$C_0"): " _a || exit 130
  else read -r -e -p "$q: " _a || exit 130; fi
  printf -v "$1" '%s' "${_a:-${3:-}}"
}

# pick_ip PROMPT [all] → REPLY = IP ("" means all). Returns 1 on cancel.
pick_ip() {
  local ans i
  db_load
  if (( ${#DB_IP[@]} == 0 )); then info "No floating IPs configured."; return 1; fi
  for i in "${!DB_IP[@]}"; do
    printf ' %s%s%2d)%s %s%s%s%s/%s%s on %s%s%s%s\n' "$C_B" "$C_C" "$(( i + 1 ))" "$C_0" "$C_B" "${DB_IP[i]}" "$C_0" \
      "$C_D" "${DB_PFX[i]}" "$C_0" "$C_BL" "${DB_IF[i]}" "$C_0" "${DB_LBL[i]:+  $C_M${DB_LBL[i]}$C_0}"
  done
  while :; do
    ask ans "$1"
    if [[ -z $ans ]]; then return 1; fi
    if [[ ${2:-} == all && $ans == [aA] ]]; then REPLY=""; return 0; fi
    if [[ $ans =~ ^[0-9]{1,4}$ ]] && (( 10#$ans >= 1 && 10#$ans <= ${#DB_IP[@]} )); then
      REPLY=${DB_IP[10#$ans - 1]}; return 0
    fi
    if norm_ip "${ans%%/*}" && db_index "$REPLY"; then REPLY=${DB_IP[REPLY]}; return 0; fi
    err "Not a listed number or managed IP: $ans"
  done
}

menu_add() {
  local ip iface label
  while :; do
    ask ip "Floating IP, e.g. 203.0.113.10 (Enter to cancel)"
    if [[ -z $ip ]]; then info "Cancelled."; return 0; fi
    if parse_ip "$ip" "" quiet; then break; fi
    err "$PARSE_ERR"
  done
  while :; do
    ask iface "Interface" "$(default_iface)"
    if iface_ok "$iface"; then break; fi
    err "$IFACE_ERR"
  done
  while :; do
    ask label "Label (optional)"
    if valid_label "$label"; then break; fi
    err "$LABEL_ERR"
  done
  OPT_IFACE=$iface OPT_LABEL=$label LABEL_SET=1
  cmd_add "$ip"
}

menu_edit() {
  local ip i nip np dp nif nl
  pick_ip "Edit which IP (number or IP; Enter to cancel)" || return 0
  ip=$REPLY; db_index "$ip"; i=$REPLY
  while :; do
    ask nip "New IP" "${DB_IP[i]}"
    if parse_ip "$nip" "" quiet; then break; fi
    err "$PARSE_ERR"
  done
  dp=${DB_PFX[i]}
  if [[ $nip == */* ]]; then dp=${nip#*/}
  elif [[ $nip == *:* && ${DB_IP[i]} != *:* ]] || [[ $nip != *:* && ${DB_IP[i]} == *:* ]]; then dp=$IP_PREFIX; fi
  nip=${nip%%/*}
  while :; do
    ask np "Prefix" "$dp"
    if parse_ip "$nip" "$np" quiet; then break; fi
    err "$PARSE_ERR"
  done
  while :; do
    ask nif "Interface" "${DB_IF[i]}"
    if iface_ok "$nif"; then break; fi
    err "$IFACE_ERR"
  done
  while :; do
    ask nl "Label ('-' clears it)" "${DB_LBL[i]}"
    if [[ $nl == - ]]; then nl=""; fi
    if valid_label "$nl"; then break; fi
    err "$LABEL_ERR"
  done
  OPT_IP=$nip OPT_PREFIX=$np OPT_IFACE=$nif OPT_LABEL=$nl LABEL_SET=1
  cmd_update "$ip"
}

menu_delete() {
  pick_ip "Delete which IP (number or IP; Enter to cancel)" || return 0
  cmd_delete "$REPLY"
}

menu_test() {
  pick_ip "Test which IP (number, IP, or 'a' for all; Enter to cancel)" all || return 0
  if [[ -z $REPLY ]]; then cmd_test; else cmd_test "$REPLY"; fi
}

menu_backups() {
  local id
  cmd_backups
  [[ -n $(printf '%s' "$BACKUP_DIR"/*/) ]] || return 0
  ask id "Backup ID to restore ('latest' = newest, Enter = cancel)"
  if [[ -z $id ]]; then return 0; fi
  if [[ $id == latest ]]; then id=""; fi
  cmd_rollback "$id"
}

menu_import() {
  local f
  ask f "netplan file to import" "$NETPLAN_FILE"
  cmd_import "$f"
}

menu_header() {
  local i live=0
  db_load; live_load
  for i in "${!DB_IP[@]}"; do
    live_state "${DB_IP[i]}" "${DB_PFX[i]}" "${DB_IF[i]}"
    if [[ $REPLY == up ]]; then live=$(( live + 1 )); fi
  done
  local lc=$C_G n=${#DB_IP[@]} rule="━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  if (( live < n )); then lc=$C_Y; fi
  if (( n > 0 && live == 0 )); then lc=$C_R; fi
  printf '\n%s%s%s\n' "$C_BL" "$rule" "$C_0"
  printf ' %s%sfloat%s %sv%s%s  %sHetzner Cloud Floating IP manager%s\n' "$C_B" "$C_C" "$C_0" "$C_D" "$FLOAT_VERSION" "$C_0" "$C_B" "$C_0"
  printf '%s%s%s\n' "$C_BL" "$rule" "$C_0"
  printf ' %sHost%s %s%s%s   %sInterface%s %s%s%s   %sIPs%s %s%d%s   %sLive%s %s%d/%d%s\n\n' \
    "$C_D" "$C_0" "$C_B" "$(hostname 2>/dev/null || uname -n)" "$C_0" \
    "$C_D" "$C_0" "$C_B" "$(default_iface)" "$C_0" \
    "$C_D" "$C_0" "$C_B" "$n" "$C_0" \
    "$C_D" "$C_0" "$lc$C_B" "$live" "$n" "$C_0"
}

# menu_item NUMBER TEXT [COLOR]
menu_item() { printf ' %s%s%2s)%s %s%s%s\n' "$C_B" "$C_C" "$1" "$C_0" "${3:-}" "$2" "$C_0"; }

menu_items() {
  menu_item 1 "List floating IPs"
  menu_item 2 "Add floating IP"
  menu_item 3 "Edit floating IP"
  menu_item 4 "Delete floating IP"
  menu_item 5 "Test floating IP(s)"
  printf '%s     ─ ─ ─%s\n' "$C_D" "$C_0"
  menu_item 6 "Apply / sync config"
  menu_item 7 "Health check"
  menu_item 8 "Backups & rollback"
  menu_item 9 "Import existing config"
  menu_item 10 "Remove ALL floating IPs" "$C_R"
  printf '%s     ─ ─ ─%s\n' "$C_D" "$C_0"
  menu_item 0 "Exit" "$C_D"
  printf '\n'
}

menu_action() {
  case $1 in
    1) cmd_list ;;
    2) menu_add ;;
    3) menu_edit ;;
    4) menu_delete ;;
    5) menu_test ;;
    6) cmd_apply ;;
    7) cmd_check ;;
    8) menu_backups ;;
    9) menu_import ;;
    10) cmd_purge ;;
  esac
}

# Run a menu action in a subshell so errors and Ctrl+C return to the menu.
run_action() {
  local rc
  printf '\n'
  # Not "( ... ) || rc=$?": that would disable set -e inside the subshell.
  trap - ERR
  set +e
  ( set -e; trap 'on_err "$?" "$LINENO"' ERR; trap - INT; trap cleanup EXIT; menu_action "$1" )
  rc=$?
  set -e
  trap 'on_err "$?" "$LINENO"' ERR
  if (( rc == 130 )); then printf '\n'; warn "Cancelled."
  elif (( rc != 0 )); then warn "The action finished with errors (exit code $rc)."; fi
}

menu() {
  local c
  is_tty || die "The interactive menu needs a terminal. Run 'float --help' for the commands."
  while :; do
    trap 'printf "\n"; exit 0' INT
    menu_header
    menu_items
    if ! read -r -p "${C_B}${C_C}›${C_0} ${C_B}Choose an option:${C_0} " c; then printf '\n'; exit 0; fi
    trap ':' INT
    c=${c// /}
    case $c in
      [1-9]|10) run_action "$c" ;;
      0|q|Q|exit|quit) exit 0 ;;
      "") continue ;;
      *) warn "Invalid choice: $c"; continue ;;
    esac
    read -r -p "${C_D}Press Enter to continue...${C_0}" _ || true
  done
}

# ----------------------------------------------------------------- main ----

usage() {
  cat <<EOF
float $FLOAT_VERSION — manage Hetzner Cloud Floating IPs with netplan

Usage:
  float                        interactive menu
  float <command> [options]    non-interactive

Commands:
  add <IP>... [-i IF] [-l TEXT] [-p N] [--no-test]
                               add one or more floating IPs (tested afterwards)
  list, ls [--json]            list floating IPs and their live state
  show <IP> [--json]           details of one floating IP
  update <IP> [--ip NEW] [-p N] [-i IF] [-l TEXT]
                               change an entry (-l "" clears the label)
  delete, rm <IP>... [-y]      remove floating IPs
  test [IP...]                 test the given IPs (default: all)
  apply, sync                  regenerate the netplan file from the database and apply it
  check, status                health check (exit code 1 on problems)
  import [FILE]                import addresses from an existing netplan file
                               (default: $NETPLAN_FILE)
  backups                      list backups
  rollback [ID]                restore the newest (or the given) backup
  purge                        remove ALL floating IPs
  install, uninstall           install or remove $BIN_PATH

Options:
  -i, --iface IF        interface (default: interface of the default route)
  -l, --label TEXT      label, max 64 characters
  -p, --prefix N        prefix length (default /32 for IPv4, /64 for IPv6)
      --ip NEW          new address (update)
      --no-test         do not test after add/update
  -y, --yes             do not ask for confirmation
      --no-apply        validate and save, but do not apply
      --try[=SECONDS]   use 'netplan try' (default 120s; needs a terminal)
      --force           overwrite a netplan file float does not own
      --json            JSON output (list, show)
  -h, --help            show this help
  -V, --version         show the version

Examples:
  float add 203.0.113.10 --label web
  float add 2a01:4f8:1:2::/64 -l web-v6      # network given: uses 2a01:4f8:1:2::1
  float update 203.0.113.10 --iface eth1 --label ""
  float delete -y 203.0.113.10
  float list --json
  float import /etc/netplan/60-my-floating-ip.yaml

Files:
  $NETPLAN_FILE (generated)   $DB_FILE   $BACKUP_DIR/
EOF
}

need_value() { [[ $# -ge 2 ]] || die "Option $1 needs a value"; }

parse_args() {
  while (( $# )); do
    case $1 in
      -y|--yes) OPT_YES=1 ;;
      --no-apply) OPT_NO_APPLY=1 ;;
      --no-test) OPT_NO_TEST=1 ;;
      --force) OPT_FORCE=1 ;;
      --json) OPT_JSON=1 ;;
      -h|--help) OPT_HELP=1 ;;
      -V|--version) printf 'float %s\n' "$FLOAT_VERSION"; exit 0 ;;
      --try) OPT_TRY=120 ;;
      --try=*) OPT_TRY=${1#*=}; [[ $OPT_TRY =~ ^[1-9][0-9]{0,4}$ ]] || die "--try needs a number of seconds" ;;
      -i|--iface|--interface) need_value "$@"; OPT_IFACE=$2; shift ;;
      --iface=*|--interface=*) OPT_IFACE=${1#*=} ;;
      -l|--label) need_value "$@"; OPT_LABEL=$2; LABEL_SET=1; shift ;;
      --label=*) OPT_LABEL=${1#*=}; LABEL_SET=1 ;;
      -p|--prefix) need_value "$@"; OPT_PREFIX=${2#/}; shift ;;
      --prefix=*) OPT_PREFIX=${1#*=}; OPT_PREFIX=${OPT_PREFIX#/} ;;
      --ip) need_value "$@"; OPT_IP=$2; shift ;;
      --ip=*) OPT_IP=${1#*=} ;;
      --) shift; ARGS+=("$@"); break ;;
      -?*) die "Unknown option: $1 (see 'float --help')" ;;
      *) ARGS+=("$1") ;;
    esac
    shift
  done
  if [[ -n $OPT_PREFIX && ! $OPT_PREFIX =~ ^[0-9]{1,3}$ ]]; then die "Invalid prefix: $OPT_PREFIX"; fi
  return 0
}

require_root() {
  if (( EUID != 0 )) && [[ -z ${FLOAT_ALLOW_NONROOT:-} ]]; then
    die "float must run as root (try: sudo float)"
  fi
}

check_deps() {
  local c missing=() hint=""
  for c in netplan ip flock awk; do have "$c" || missing+=("$c"); done
  (( ${#missing[@]} )) || return 0
  for c in "${missing[@]}"; do
    case $c in
      netplan) hint+=" netplan.io" ;;
      ip) hint+=" iproute2" ;;
      flock) hint+=" util-linux" ;;
      awk) hint+=" mawk" ;;
    esac
  done
  die "Missing required commands: ${missing[*]}. Install them with: apt install${hint}"
}

main() {
  local cmd
  parse_args "$@"
  if (( OPT_HELP )); then usage; return 0; fi
  cmd=${ARGS[0]:-}
  ARGS=("${ARGS[@]:1}")
  case $cmd in
    help) usage; return 0 ;;
    version) printf 'float %s\n' "$FLOAT_VERSION"; return 0 ;;
  esac
  require_root
  case $cmd in
    install) self_install verbose; return 0 ;;
    uninstall) cmd_uninstall; return 0 ;;
  esac
  check_deps
  self_install
  if [[ -n $OPT_TRY ]] && ! is_tty; then die "--try needs an interactive terminal (netplan try asks for confirmation)."; fi
  case $cmd in
    "") menu ;;
    add) cmd_add "${ARGS[@]}" ;;
    list|ls) cmd_list ;;
    show) cmd_show "${ARGS[@]}" ;;
    update|edit) cmd_update "${ARGS[@]}" ;;
    delete|rm|remove) cmd_delete "${ARGS[@]}" ;;
    test) cmd_test "${ARGS[@]}" ;;
    apply|sync) cmd_apply ;;
    check|status) cmd_check ;;
    import) cmd_import "${ARGS[@]}" ;;
    backups) cmd_backups ;;
    rollback) cmd_rollback "${ARGS[@]}" ;;
    purge) cmd_purge ;;
    *) die "Unknown command: $cmd (see 'float --help')" ;;
  esac
}

# Not "main || ...": that would disable set -e for the whole script.
main "$@"
