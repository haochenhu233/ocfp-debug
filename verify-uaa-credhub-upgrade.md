# Verify the UAA / CredHub upgrade (CVE patch)

## What this is

After bumping UAA (target 79.12.0) and CredHub (target 2.16.2) for the Java4Shell
CVE, this checks the upgrade actually landed, the VMs are healthy, logins still
work under the UAA 79.x exact redirect-uri default, and the vulnerable Java is
gone from the VM. Work top to bottom. An early failure makes the later steps moot.

Placeholders: `<env>-cf` the cf deployment name, `<uaa-host>` the real UAA host
(derive it, do not guess, see uaa-redirect-uri-check.md Step 0), `<env>` the bosh
environment alias.

## Step 1: confirm the new releases deployed

```bash
bosh -d <env>-cf releases | grep -iE 'uaa|credhub'
# or straight from the deployed manifest (no yq needed):
bosh -d <env>-cf manifest | bosh int /dev/stdin --path /releases/name=uaa/version
bosh -d <env>-cf manifest | bosh int /dev/stdin --path /releases/name=credhub/version
```

Expect uaa `79.12.0` and credhub `2.16.2`. If the old version still shows, the
deploy did not pick up the new release and nothing below matters.

## Step 2: confirm the VMs came back healthy

```bash
bosh -d <env>-cf instances --ps | grep -iE 'uaa|credhub'
```

Every process should read `running`. A uaa or credhub job stuck in `failing`
after the bump is the first thing to catch. If `instances --ps` looks off, ssh in
and run `monit summary`.

## Step 3: confirm the live process reports the new version

```bash
curl -sk https://<uaa-host>/info | jq -r '.app.version'      # expect 79.12.0
```

This proves the running process is the new one, not just the manifest.

## Step 4: log in to uaac as the admin client

```bash
uaac target https://<uaa-host>
# admin client secret comes from Vault/CredHub, not the manifest:
#   safe read <path>/uaa/admin_client_secret
#   or: credhub get -n /.../uaa_admin_client_secret
uaac token client get admin -s <uaa_admin_client_secret>
```

Note: `uaac me` fails here, and that is expected, not a problem. `me` calls
`/userinfo`, which needs a user token from a password login. `token client get`
is a client_credentials token with no user behind it, so `me` has nothing to
return. Ignore it.

Confirm the token and its scopes instead:

```bash
uaac context        # target, client, token scopes
uaac token decode   # decodes the JWT, check scope and exp
```

You want `clients.read` or `uaa.admin` in the scopes, otherwise Step 5 will 403.

## Step 5: the real login test, enumerate redirect URIs (79.x exact-match risk)

The version landing is not the real test. The real test is that the exact-match
redirect default in 79.x did not break a login.

```bash
# uaac curl prints the request line and response headers before the JSON, so strip
# to the first { before jq, or jq errors "Invalid numeric literal at line 1, column 4".
uaac curl '/oauth/clients?count=1000' | sed -n '/^{/,$p' \
  | jq -r '.resources[]
      | select(.redirect_uri != null and .redirect_uri != [])
      | select((.authorized_grant_types|index("authorization_code")) or (.authorized_grant_types|index("implicit")))
      | "\(.client_id)\t\(.redirect_uri)"'

# sanity: did you pull all of them, or hit a page limit?
uaac curl '/oauth/clients?count=1000' | sed -n '/^{/,$p' | jq '.totalResults'
```

Read the result. You are clear if the list is empty or every entry is a full
exact callback URL. You have a problem if any entry has a wildcard (`*`), a base
or prefix URL shorter than the real callback path, or a subdomain pattern. For a
problem, see uaa-redirect-uri-check.md Step 3 (register exact URLs, or the
matching_mode: legacy bridge opsfile).

Then click through one real browser login by hand (the apps/stratos console, and
`cf ssh` to an app). Those use the authorization_code flow, which is where
exact-match actually bites.

## Step 6: confirm the CVE is actually gone (the patched JRE on the VM)

Version numbers do not prove the vulnerable Java is gone. Read the bundled JRE.

```bash
bosh -d <env>-cf ssh uaa/0     -c '/var/vcap/packages/*jre*/bin/java -version 2>&1'
bosh -d <env>-cf ssh credhub/0 -c '/var/vcap/packages/*jre*/bin/java -version 2>&1'
```

If the glob misses, find the runtime first:

```bash
bosh -d <env>-cf ssh uaa/0 -c 'ls -d /var/vcap/packages/*jre* /var/vcap/packages/*jdk* 2>/dev/null'
```

Compare the printed Java version against the fixed version in the release notes
for uaa 79.12.0 and credhub 2.16.2 (credhub 2.16.2 ships the CVE-fixed BellSoft
JRE 25.0.5.1). If the VM still reports the old Java, the release bumped but the
vulnerable package rode along, which is exactly what to flag.

## BOSH director UAA

The director also moves to 79.12.0 and is not affected by the redirect change (its
clients use client_credentials and password grants, no redirect_uri). See
uaa-redirect-uri-check.md. Still confirm it came back healthy:

```bash
bosh -e <env> login        # password grant, should succeed
bosh -e <env> vms          # director is answering
```
