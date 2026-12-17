# Rebuild a stopped app's droplet onto a new buildpack (keep it stopped)

## What this is

A DR or standby foundation keeps its apps in the stopped state. A stopped app does
not pick up a new buildpack on its own, and `cf start` will not give it one either,
because `cf start` reuses the existing droplet, which still carries the old
buildpack. The only thing that refreshes the droplet is a stage.

`cf restage` would stage a new droplet, but it always restarts the app at the end,
and there is no flag to suppress that. So for a stopped app you drive the v3 API
directly. You stage a fresh droplet, point the app at it, and leave the app stopped.
When DR is activated the app starts straight onto the new buildpack.

This file validates every command on one app first, then batches the whole set. Run
it in SBX before you touch any other foundation.

Placeholders:

- `<org>` and `<space>` : the org and space holding the apps. For SCS backing apps
  this is typically org `system`, space `scs`.
- `<app>` : the single app you test with first.
- `<target-buildpack>` : the buildpack name as the apps reference it, for example
  `java_buildpack`.
- `<target-version>` : the buildpack version you expect after staging, for example
  `5.1.4`.

## The model, in one paragraph

An app is three things. The package is your bits. A build stages a package with a
buildpack and produces a droplet. The droplet is the runnable image, with the
buildpack baked in. An app runs its current droplet. So the buildpack an app runs
is frozen into its current droplet at stage time. To patch a stopped app you make a
new droplet, set it as current, and never start the app.

## Step 0: target and confirm the buildpack is uploaded

```bash
cf target -o <org> -s <space>

# the new buildpack version is live in the foundation
cf buildpacks | grep -i <target-buildpack>      # expect a row showing <target-version>
```

If the new version is not listed, stop. There is nothing to stage onto yet.

## Step 1: pick one stopped test app

```bash
SPACE_GUID=$(cf space <space> --guid)

# list SCS backing apps with their state
cf curl "/v3/apps?per_page=5000&space_guids=$SPACE_GUID" \
  | jq -r '.resources[] | select(.name|test("^(config-server|service-registry)-")) | "\(.state)\t\(.name)"' \
  | sort > /tmp/scs-apps-by-state.txt

grep -c '^STOPPED' /tmp/scs-apps-by-state.txt    # how many are stopped
grep -c '^STARTED' /tmp/scs-apps-by-state.txt    # how many are started

# grab the first stopped one to test with
app=$(grep '^STOPPED' /tmp/scs-apps-by-state.txt | head -1 | cut -f2)
echo "testing with: $app"
```

## Step 2: confirm the buildpack pin on that app

A new build uses whatever the app references. If the app references the buildpack by
name, the build pulls the current version, which is what you want. If it pins a
specific version or a URL, the build will stage on that pin, not the new version.

```bash
cf curl "/v3/apps/$(cf app "$app" --guid)" | jq -r '.lifecycle.data.buildpacks'
# expect ["<target-buildpack>"], a plain name. A version suffix or a URL needs fixing first.
```

## Step 3: rebuild the droplet without starting the app

Walk these one at a time the first time, so you see each result.

```bash
# 3a. the app GUID. The API works on GUIDs, not names.
app_guid=$(cf app "$app" --guid)
echo "$app_guid"

# 3b. the newest READY package (the app's bits)
pkg=$(cf curl "/v3/apps/$app_guid/packages?states=READY&order_by=-created_at&per_page=1" \
      | jq -r '.resources[0].guid')
echo "package: $pkg"

# 3c. stage a fresh droplet on the current buildpack. This is the rebuild.
#     It does NOT restart the app. Returns a build in state STAGING.
build=$(cf curl /v3/builds -X POST -d "{\"package\":{\"guid\":\"$pkg\"}}" | jq -r '.guid')
echo "build: $build"

# 3d. wait for staging to finish
while :; do
  st=$(cf curl "/v3/builds/$build" | jq -r '.state')
  echo "build state: $st"
  [ "$st" = STAGED ] && break
  [ "$st" = FAILED ] && { echo "STAGING FAILED"; cf curl "/v3/builds/$build" | jq -r '.error'; break; }
  sleep 5
done

# 3e. the droplet the build produced
droplet=$(cf curl "/v3/builds/$build" | jq -r '.droplet.guid')
echo "droplet: $droplet"

# 3f. point the app at the new droplet. The app stays STOPPED.
cf curl "/v3/apps/$app_guid/relationships/current_droplet" -X PATCH \
   -d "{\"data\":{\"guid\":\"$droplet\"}}" | jq -r '.data.guid'
```

## Step 4: verify the swap landed and the app is still stopped

`cf app` reads the buildpack from the current droplet, so once you point the app at
the new droplet it shows the new version with no start needed. That is the quick
check.

```bash
cf app "$app" | grep -A3 buildpack      # shows <target-version>, app still stopped
```

If you want the authoritative read straight from the droplet, or you are scripting
the check, read the droplet directly.

```bash
# the current droplet now carries the new buildpack
cf curl "/v3/apps/$app_guid/droplets/current" \
  | jq -r '.buildpacks[] | "\(.name) \(.version)  \(.detect_output)"'
# expect <target-buildpack> <target-version> ...

# the app never started
cf curl "/v3/apps/$app_guid" | jq -r '.state'     # expect STOPPED
```

## Step 5 (optional): prove it actually runs on the new buildpack, then re-stop

Step 4 already confirms the droplet carries the new buildpack without starting
anything. Do this step only if you also want to confirm the new droplet actually
boots and the patched JRE is live. It starts the app, so do it on the test app alone
and stop it again right after.

```bash
cf start "$app"
# confirm the live JRE if this is a Java app
cf ssh "$app" -c 'pid=$(pgrep -n -f java); exe=$(readlink -f /proc/$pid/exe); "$exe" -version'
cf stop "$app"                          # back to the DR resting state
```

## Step 6: run the whole set

Once the single app passes, apply the same steps to every stopped SCS app. Save the
per-app logic to a script, then drive it with capped concurrency.

```bash
cat > /tmp/rebuild-one.sh <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
app="$1"
app_guid=$(cf app "$app" --guid)
pkg=$(cf curl "/v3/apps/$app_guid/packages?states=READY&order_by=-created_at&per_page=1" | jq -r '.resources[0].guid')
if [ -z "$pkg" ] || [ "$pkg" = null ]; then echo "FAIL-NOPKG $app"; exit 1; fi
build=$(cf curl /v3/builds -X POST -d "{\"package\":{\"guid\":\"$pkg\"}}" | jq -r '.guid')
for _ in $(seq 1 120); do
  st=$(cf curl "/v3/builds/$build" | jq -r '.state')
  [ "$st" = STAGED ] && break
  [ "$st" = FAILED ] && { echo "FAIL-STAGE $app"; exit 1; }
  sleep 5
done
[ "$st" = STAGED ] || { echo "FAIL-TIMEOUT $app"; exit 1; }
droplet=$(cf curl "/v3/builds/$build" | jq -r '.droplet.guid')
cf curl "/v3/apps/$app_guid/relationships/current_droplet" -X PATCH -d "{\"data\":{\"guid\":\"$droplet\"}}" >/dev/null
echo "OK $app"
SCRIPT
chmod +x /tmp/rebuild-one.sh

# the list of stopped SCS apps (from Step 1)
grep '^STOPPED' /tmp/scs-apps-by-state.txt | cut -f2 > /tmp/scs-stopped.txt
wc -l /tmp/scs-stopped.txt

# run, 8 at a time, logging every result. The API rate limiter is the first thing
# to watch. If it is off (no X-RateLimit headers), the limit is Diego staging
# throughput instead, so start at 8 and raise only if staging keeps up.
cat /tmp/scs-stopped.txt | xargs -P 8 -I{} /tmp/rebuild-one.sh {} 2>&1 | tee /tmp/rebuild.log

# retry only the failures
grep -E '^FAIL' /tmp/rebuild.log | awk '{print $2}' | sort -u > /tmp/scs-retry.txt
cat /tmp/scs-retry.txt | xargs -P 4 -I{} /tmp/rebuild-one.sh {} 2>&1 | tee -a /tmp/rebuild.log
```

## Step 7: final sweep

Confirm every app carries the new buildpack and is still stopped.

```bash
while read app; do
  g=$(cf app "$app" --guid)
  bp=$(cf curl "/v3/apps/$g/droplets/current" | jq -r '.buildpacks[0].version')
  state=$(cf curl "/v3/apps/$g" | jq -r '.state')
  echo "$app  droplet=$bp  state=$state"
done < /tmp/scs-stopped.txt | tee /tmp/rebuild-verify.txt

# anything not on the target version, or not stopped, stands out
grep -vE "<target-version>.*STOPPED" /tmp/rebuild-verify.txt
```

Any app whose droplet is not `<target-version>`, or whose state is not `STOPPED`,
needs another look. A clean run leaves every app on the new buildpack and still at
rest, ready to start onto the patched buildpack when DR is activated.

## Notes

- Staging still runs a short-lived container on a cell for each app. Nothing runs
  long-lived afterward, but the staging load is real, so watch cell capacity on the
  first wave.
- This never changes the app's desired state. A stopped app stays stopped the whole
  time. The only step that starts anything is the optional Step 5.
- The same sequence works on a started app too, but for a started app `cf restage`
  is simpler, since the restart it adds is what you want there.
