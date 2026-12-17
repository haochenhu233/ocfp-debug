#!/usr/bin/env bash
#
# Rebuild the droplet of stopped SCS backing apps onto a new java-buildpack,
# without starting them. For DR / standby foundations.
#
# Each app: stage a fresh droplet from its current package on the current
# buildpack, set it as the app's current droplet, leave the app STOPPED.
# Logs one line per app: OK / WARN / FAIL, with a state + droplet check.
#
# Usage:
#   ./scs-rebuild-stopped.sh                 # all matching stopped apps
#   ./scs-rebuild-stopped.sh app1 app2 ...   # only these apps (quick test)
#   LIMIT=5 ./scs-rebuild-stopped.sh         # first 5 matching apps (quick test)
#   DRYRUN=1 ./scs-rebuild-stopped.sh        # just list what it would do
#   CONCURRENCY=10 ./scs-rebuild-stopped.sh  # change parallelism
#
# Tunables (env overrides):
ORG=${ORG:-system}
SPACE=${SPACE:-scs}
NAME_RE=${NAME_RE:-'^(config-server|service-registry)-'}
TARGET_VER=${TARGET_VER:-5.1.4}        # buildpack version you expect after staging
CONCURRENCY=${CONCURRENCY:-8}
LIMIT=${LIMIT:-0}                      # 0 = all; N = only the first N (testing)
ONLY_STOPPED=${ONLY_STOPPED:-1}        # 1 = only STOPPED apps (DR). 0 = any state
DRYRUN=${DRYRUN:-0}
LOG=${LOG:-/tmp/scs-rebuild-$(date +%Y%m%d-%H%M%S).log}

# ---- worker: rebuild one app. Invoked as "$0 --one <app>". One log line out. ----
if [ "${1:-}" = "--one" ]; then
  app="$2"

  g=$(cf app "$app" --guid 2>/dev/null)
  [ -n "$g" ] || { echo "FAIL-GUID       $app"; exit 1; }

  pkg=$(cf curl "/v3/apps/$g/packages?states=READY&order_by=-created_at&per_page=1" \
        | jq -r '.resources[0].guid')
  [ -n "$pkg" ] && [ "$pkg" != null ] || { echo "FAIL-NOPKG      $app"; exit 1; }

  build=$(cf curl /v3/builds -X POST -d "{\"package\":{\"guid\":\"$pkg\"}}" | jq -r '.guid')
  [ -n "$build" ] && [ "$build" != null ] || { echo "FAIL-BUILD      $app"; exit 1; }

  st=""
  i=0
  while [ "$i" -lt 180 ]; do          # up to ~15 min of staging
    st=$(cf curl "/v3/builds/$build" | jq -r '.state')
    [ "$st" = STAGED ] && break
    if [ "$st" = FAILED ]; then
      err=$(cf curl "/v3/builds/$build" | jq -r '.error' | tr -d '\n')
      echo "FAIL-STAGE      $app  ($err)"; exit 1
    fi
    i=$((i+1)); sleep 5
  done
  [ "$st" = STAGED ] || { echo "FAIL-TIMEOUT    $app"; exit 1; }

  droplet=$(cf curl "/v3/builds/$build" | jq -r '.droplet.guid')
  cf curl "/v3/apps/$g/relationships/current_droplet" -X PATCH \
     -d "{\"data\":{\"guid\":\"$droplet\"}}" >/dev/null \
     || { echo "FAIL-SETDROPLET $app"; exit 1; }

  # state check: confirm the app carries the new buildpack AND stayed stopped
  state=$(cf curl "/v3/apps/$g" | jq -r '.state')
  ver=$(cf curl "/v3/apps/$g/droplets/current" | jq -r '.buildpacks[0].version')
  vernorm=${ver#v}                        # java-buildpack reports e.g. v5.1.4
  tgtnorm=${TARGET_VER#v}
  if [ "$vernorm" = "$tgtnorm" ] && [ "$state" = STOPPED ]; then
    echo "OK              $app  state=$state  droplet=$ver"
  else
    echo "WARN            $app  state=$state  droplet=$ver  (expected STOPPED / $TARGET_VER)"
  fi
  exit 0
fi

# ---- orchestrator ----
set -uo pipefail
cf target -o "$ORG" -s "$SPACE" >/dev/null

SPACE_GUID=$(cf space "$SPACE" --guid)
LIST=$(mktemp)

if [ "$#" -gt 0 ]; then
  # explicit app names given on the command line
  for a in "$@"; do echo "$a"; done > "$LIST"
else
  # enumerate matching apps, filter by state, optionally cap with LIMIT
  cf curl "/v3/apps?per_page=5000&space_guids=$SPACE_GUID" \
    | jq -r --arg re "$NAME_RE" \
        '.resources[] | select(.name|test($re)) | [.state, .name] | @tsv' \
    > "${LIST}.raw"

  if [ "$ONLY_STOPPED" = "1" ]; then
    grep '^STOPPED' "${LIST}.raw" | cut -f2 > "$LIST"
  else
    cut -f2 "${LIST}.raw" > "$LIST"
  fi

  if [ "$LIMIT" -gt 0 ]; then
    head -n "$LIMIT" "$LIST" > "${LIST}.lim" && mv "${LIST}.lim" "$LIST"
  fi
fi

COUNT=$(wc -l < "$LIST" | tr -d ' ')
echo "apps to process: $COUNT   concurrency: $CONCURRENCY   target: $TARGET_VER"
echo "log: $LOG"

if [ "$DRYRUN" = "1" ]; then
  echo "---- DRYRUN, would process ----"
  cat "$LIST"
  rm -f "$LIST" "${LIST}.raw"
  exit 0
fi

[ "$COUNT" -gt 0 ] || { echo "nothing to do"; rm -f "$LIST" "${LIST}.raw"; exit 0; }

# run, N at a time, every result captured in the log
cat "$LIST" | xargs -P "$CONCURRENCY" -I{} "$0" --one {} 2>&1 | tee "$LOG"

echo
echo "==== summary ===="
echo "OK   : $(grep -c '^OK'   "$LOG")"
echo "WARN : $(grep -c '^WARN' "$LOG")"
echo "FAIL : $(grep -c '^FAIL' "$LOG")"
echo
if grep -q '^FAIL\|^WARN' "$LOG"; then
  echo "retry these (re-run the script with them as args):"
  grep -E '^FAIL|^WARN' "$LOG" | awk '{print $2}' | sort -u
fi

rm -f "$LIST" "${LIST}.raw"
