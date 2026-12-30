#!/usr/bin/env bash
#
# abuseipdb.sh - look up one or more IPs on AbuseIPDB
#
# Usage:
#   abuseipdb.sh 1.2.3.4
#   abuseipdb.sh 1.2.3.4,5.6.7.8
#   abuseipdb.sh ips.txt              (one IP per line, # comments allowed)
#   abuseipdb.sh -d 30 1.2.3.4        (only count reports from the last 30 days)
#
# API key, first match wins (never commit it to the repo):
#   1. $ABUSEIPDB_API_KEY
#   2. ~/.config/abuseipdb/key
#   3. hidden prompt
#
# Needs: bash, curl, jq. Uses dig or host for rDNS if AbuseIPDB has none.

API_URL="https://api.abuseipdb.com/api/v2/check"
KEY_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/abuseipdb/key"

usage() {
  cat <<'EOF'
Usage: abuseipdb.sh [-d days] <ip | ip,ip,... | file.txt>

  -d days   Only count reports from the last N days (1-365, default 90)
  -h        Show this help

API key: set ABUSEIPDB_API_KEY, or save it in ~/.config/abuseipdb/key
EOF
}

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
warn() { printf '%s! %s%s\n' "$YELLOW" "$*" "$RESET" >&2; }

is_ip() {
  local ip=$1 octet
  if [[ $ip =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    for octet in "${BASH_REMATCH[@]:1}"; do
      (( 10#$octet <= 255 )) || return 1
    done
    return 0
  fi
  [[ $ip == *:*:* && $ip =~ ^[0-9A-Fa-f:.]+$ ]]
}

add_ip() {
  local ip=$1 seen
  ip=${ip%%#*}
  ip=${ip//[[:space:]]/}
  [[ -n $ip ]] || return 0
  if ! is_ip "$ip"; then
    warn "Skipping invalid IP: $ip"
    FAILED=1
    return 0
  fi
  for seen in "${IPS[@]}"; do
    [[ $seen == "$ip" ]] && return 0
  done
  IPS+=("$ip")
}

load_key() {
  API_KEY=${ABUSEIPDB_API_KEY:-}
  if [[ -z $API_KEY && -r $KEY_FILE ]]; then
    API_KEY=$(<"$KEY_FILE")
  fi
  if [[ -z $API_KEY ]] && { : </dev/tty; } 2>/dev/null; then
    read -rsp 'AbuseIPDB API key: ' API_KEY </dev/tty
    echo >&2
  fi
  API_KEY=${API_KEY//[[:space:]]/}
  [[ -n $API_KEY ]] || die "no API key. Set ABUSEIPDB_API_KEY or save it in $KEY_FILE"
  [[ $API_KEY =~ ^[A-Za-z0-9]+$ ]] || die "the API key contains unexpected characters"
}

rdns() {
  local name=""
  if command -v dig >/dev/null 2>&1; then
    name=$(dig +short +time=2 +tries=1 -x "$1" 2>/dev/null </dev/null | grep -v '^;' | head -n1)
  elif command -v host >/dev/null 2>&1; then
    name=$(host -W 2 "$1" 2>/dev/null </dev/null | awk '/pointer/ {print $NF; exit}')
  fi
  name=${name%.}
  name=${name//[[:cntrl:]]/}
  printf '%s' "${name:--}"
}

score_colour() {
  if   (( $1 >= 75 )); then printf '%s' "$RED"
  elif (( $1 >= 25 )); then printf '%s' "$YELLOW"
  else printf '%s' "$GREEN"
  fi
}

# Adds one tab-separated row to ROWS: ip, score, reports, last report, host, provider.
# Returns 2 when there is no point trying the remaining IPs.
lookup() {
  local ip=$1 response code body detail row score reports last host provider

  # The key goes in through stdin so it never shows up in `ps`.
  if ! response=$(curl -sS --max-time 20 -G "$API_URL" \
      --data-urlencode "ipAddress=$ip" \
      --data-urlencode "maxAgeInDays=$DAYS" \
      -H 'Accept: application/json' \
      -w '\n%{http_code}' -K - <<<"header = \"Key: $API_KEY\""); then
    warn "$ip: request failed"
    return 1
  fi

  code=${response##*$'\n'}
  body=${response%$'\n'*}

  if [[ $code != 200 ]]; then
    detail=$(jq -r '.errors[0].detail // empty' <<<"$body" 2>/dev/null)
    warn "$ip: HTTP $code${detail:+ - $detail}"
    [[ $code == 401 || $code == 429 ]] && return 2
    return 1
  fi

  row=$(jq -er '
    def clean: tostring | gsub("[[:cntrl:]]"; "") | if . == "" then "-" else . end;
    .data | [
      .ipAddress,
      .abuseConfidenceScore,
      .totalReports,
      (if .lastReportedAt then (.lastReportedAt[0:19] | sub("T"; " ")) + " UTC" else "Never" end),
      (.hostnames // [] | join(", ")),
      (.isp // "")
    ] | map(clean) | join("\t")' <<<"$body" 2>/dev/null) || {
    warn "$ip: could not read the API response"
    return 1
  }

  IFS=$'\t' read -r ip score reports last host provider <<<"$row"
  [[ $host == - ]] && host=$(rdns "$ip")
  ROWS+=("$ip"$'\t'"$score"$'\t'"$reports"$'\t'"$last"$'\t'"$host"$'\t'"$provider")
}

print_card() {
  local ip score reports last host provider
  IFS=$'\t' read -r ip score reports last host provider <<<"$1"
  printf '\n'
  printf '  %sIP%s            %s%s%s\n' "$DIM" "$RESET" "$BOLD" "$ip" "$RESET"
  printf '  %sScore%s         %s%s%%%s\n' "$DIM" "$RESET" "$BOLD$(score_colour "$score")" "$score" "$RESET"
  printf '  %sReports%s       %s (last %s days)\n' "$DIM" "$RESET" "$reports" "$DAYS"
  printf '  %sLast report%s   %s\n' "$DIM" "$RESET" "$last"
  printf '  %srDNS%s          %s\n' "$DIM" "$RESET" "$host"
  printf '  %sProvider%s      %s\n\n' "$DIM" "$RESET" "$provider"
}

print_table() {
  local row ip score reports last host provider line
  local w_ip=2 w_last=11 w_host=4 w_prov=8

  for row in "${ROWS[@]}"; do
    IFS=$'\t' read -r ip score reports last host provider <<<"$row"
    (( ${#ip} > w_ip )) && w_ip=${#ip}
    (( ${#last} > w_last )) && w_last=${#last}
    (( ${#host} > w_host )) && w_host=${#host}
    (( ${#provider} > w_prov )) && w_prov=${#provider}
  done

  printf -v line '%*s' $(( w_ip + 5 + 7 + w_last + w_host + w_prov + 10 )) ''
  line=${line// /-}

  printf '\n%s%-*s  %5s  %7s  %-*s  %-*s  %s%s\n' "$BOLD" \
    "$w_ip" IP SCORE REPORTS "$w_last" 'LAST REPORT' "$w_host" RDNS PROVIDER "$RESET"
  printf '%s%s%s\n' "$DIM" "$line" "$RESET"

  for row in "${ROWS[@]}"; do
    IFS=$'\t' read -r ip score reports last host provider <<<"$row"
    printf '%-*s  %s%5s%s  %7s  %-*s  %-*s  %s\n' \
      "$w_ip" "$ip" "$(score_colour "$score")" "$score%" "$RESET" "$reports" \
      "$w_last" "$last" "$w_host" "$host" "$provider"
  done
  printf '\n%s%d IPs checked, reports from the last %s days%s\n\n' "$DIM" "${#ROWS[@]}" "$DAYS" "$RESET"
}

main() {
  local opt arg line ip status parts
  DAYS=90 FAILED=0 IPS=() ROWS=()
  RED='' YELLOW='' GREEN='' BOLD='' DIM='' RESET=''
  if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
    RED=$'\e[31m' YELLOW=$'\e[33m' GREEN=$'\e[32m'
    BOLD=$'\e[1m' DIM=$'\e[2m' RESET=$'\e[0m'
  fi

  while getopts ':d:h' opt; do
    case $opt in
      d) DAYS=$OPTARG ;;
      h) usage; exit 0 ;;
      *) usage >&2; exit 1 ;;
    esac
  done
  shift $((OPTIND - 1))

  [[ $# -gt 0 ]] || { usage >&2; exit 1; }
  [[ $DAYS =~ ^[0-9]{1,3}$ ]] && (( 10#$DAYS >= 1 && 10#$DAYS <= 365 )) || die "-d must be between 1 and 365"
  DAYS=$((10#$DAYS))
  command -v curl >/dev/null 2>&1 || die "curl is not installed"
  command -v jq >/dev/null 2>&1 || die "jq is not installed (apt install jq / dnf install jq / brew install jq)"

  for arg in "$@"; do
    if [[ -f $arg ]]; then
      while IFS= read -r line || [[ -n $line ]]; do
        add_ip "$line"
      done <"$arg"
    elif [[ $arg == *.txt ]]; then
      die "file not found: $arg"
    else
      IFS=',' read -ra parts <<<"$arg"
      for ip in "${parts[@]}"; do add_ip "$ip"; done
    fi
  done
  [[ ${#IPS[@]} -gt 0 ]] || die "no valid IPs to look up"

  load_key

  for ip in "${IPS[@]}"; do
    lookup "$ip"
    status=$?
    (( status == 0 )) || FAILED=1
    if (( status == 2 )); then
      warn "Stopping: bad API key or rate limit reached"
      break
    fi
  done

  if (( ${#ROWS[@]} == 1 && ${#IPS[@]} == 1 )); then
    print_card "${ROWS[0]}"
  elif (( ${#ROWS[@]} > 0 )); then
    print_table
  fi
  exit "$FAILED"
}

main "$@"
