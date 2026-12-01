#!/usr/bin/env bash
#
# Allow this GitHub runner's own address through PostgreSQL server firewalls for
# one job, and remove the rule again at the end of the job.
#
# Why. The production and devtest servers allow only "Azure services" (the
# 0.0.0.0 rule). GitHub's hosted runners usually have an Azure address, but not
# always: on 2026-11-18 and 2026-11-19 the dev database sync timed out in
# pg_dump while production was Ready. A firewall drops the packets with no
# reply, so a blocked runner sees only "Connection timed out". A rule for the
# runner's own address makes the result the same on every runner.
#
# Put the rule name in the job's env and pass it to both commands. Make it
# unique per run and attempt (github.run_id + github.run_attempt), so that two
# jobs never share a rule and "close" never removes a rule another job uses.
# Run "close" with if: always(), so a failed or cancelled job removes its rule.
#
# Usage:
#   db-firewall.sh open  <rule-name> <resource-group>/<server> [...]
#   db-firewall.sh close <rule-name> <resource-group>/<server> [...]
#
# "close" treats a missing rule as done, so it is safe to run when "open"
# failed. If "close" fails, it prints the command to remove the rule by hand.
# To find rules a dead job left behind (the name carries the run id):
#   az postgres flexible-server firewall-rule list -g <rg> -s <server> \
#     --query "[?starts_with(name, 'gh-runner-')].name" -o tsv
#
set -uo pipefail

# The subscription's auto-tagging writes tags to the server about a minute after
# any change to it, including the rule this script just added. While that write
# runs, the server answers ServerIsBusy. Seen on devtest 2026-12-01.
ATTEMPTS=5
RETRY_DELAY=30

# Print this runner's public IPv4 address. Two services, so one outage does not
# stop the build.
runner_ip() {
  local url ip
  for url in https://api.ipify.org https://checkip.amazonaws.com; do
    ip=$(curl -fsS --max-time 10 "$url" 2>/dev/null | tr -d '[:space:]')
    if [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
      echo "$ip"
      return 0
    fi
  done
  echo "::error::Could not find this runner's public IPv4 address." >&2
  return 1
}

split_target() {
  # "<rg>/<server>" -> RG and SERVER
  RG="${1%%/*}"
  SERVER="${1#*/}"
  if [ -z "$RG" ] || [ -z "$SERVER" ] || [ "$RG" = "$1" ]; then
    echo "::error::Bad target '$1' - expected <resource-group>/<server>."
    exit 2
  fi
}

open_rule() {
  local rule="$1" ip="$2" target out n
  shift 2
  for target in "$@"; do
    split_target "$target"
    for n in $(seq 1 "$ATTEMPTS"); do
      if out=$(az postgres flexible-server firewall-rule create \
          -g "$RG" -s "$SERVER" -n "$rule" \
          --start-ip-address "$ip" --end-ip-address "$ip" -o none 2>&1); then
        echo "Allowed $ip through the $SERVER firewall (rule $rule)."
        continue 2
      fi
      echo "::warning::Firewall rule on $SERVER failed (attempt $n/$ATTEMPTS): $out"
      [ "$n" -lt "$ATTEMPTS" ] && sleep "$RETRY_DELAY"
    done
    echo "::error::Could not add firewall rule $rule on $SERVER. Is the server running? Production is stopped nights and weekends (weekdays 11:30-22:30 UTC only)."
    return 1
  done
}

rule_exists() {
  local out
  if out=$(az postgres flexible-server firewall-rule show \
      -g "$RG" -s "$SERVER" -n "$1" --query name -o tsv 2>&1); then
    return 0
  fi
  if grep -qiE 'ResourceNotFound|NotFound|could not be found|was not found' <<< "$out"; then
    return 1
  fi
  echo "::warning::Could not read firewall rule $1 on $SERVER: $out" >&2
  return 2
}

close_rule() {
  local rule="$1" target n rc out failed=0
  shift
  for target in "$@"; do
    split_target "$target"
    for n in $(seq 1 "$ATTEMPTS"); do
      rule_exists "$rule"; rc=$?
      if [ "$rc" -eq 1 ]; then
        echo "Firewall rule $rule is not on $SERVER - nothing to remove."
        continue 2
      fi
      if [ "$rc" -eq 0 ]; then
        if out=$(az postgres flexible-server firewall-rule delete \
            -g "$RG" -s "$SERVER" -n "$rule" --yes -o none 2>&1); then
          echo "Removed firewall rule $rule from $SERVER."
          continue 2
        fi
        echo "::warning::Removing firewall rule from $SERVER failed (attempt $n/$ATTEMPTS): $out"
      fi
      [ "$n" -lt "$ATTEMPTS" ] && sleep "$RETRY_DELAY"
    done
    echo "::error::Firewall rule $rule is still on $SERVER. Remove it by hand: az postgres flexible-server firewall-rule delete -g $RG -s $SERVER -n $rule --yes"
    failed=1
  done
  return "$failed"
}

usage() {
  echo "Usage: db-firewall.sh open|close <rule-name> <resource-group>/<server> [...]" >&2
  exit 2
}

[ $# -ge 3 ] || usage
cmd="$1"
rule="$2"
shift 2

if ! [[ "$rule" =~ ^[0-9A-Za-z_-]{3,128}$ ]]; then
  echo "::error::Bad rule name '$rule' - use 3 to 128 of 0-9 a-z A-Z - _."
  exit 2
fi

case "$cmd" in
  open)
    ip=$(runner_ip) || exit 1
    echo "Runner public address: $ip"
    open_rule "$rule" "$ip" "$@" || exit 1
    ;;
  close)
    close_rule "$rule" "$@" || exit 1
    ;;
  *)
    usage
    ;;
esac
