# UAA redirect-uri matching check (79.0.0 breaking change)

## What this is

UAA 79.0.0 flips the default of `uaa.client.redirect_uri.matching_mode` from
`legacy` to `exact`. The client's current UAA (78.4.0) runs on the `legacy`
default, so the behavior changes on upgrade even if nothing in the manifest changes.

From the uaa-release job spec:

- `legacy` : unsafe matching. `https://example.com` also matches all subdomains
  and all paths of it.
- `exact` : RFC6749 exact matching. The registered redirect URI must match the
  callback exactly.

A client can break without any `*` in it. Under `legacy`, a client registered
with `https://app.example.com` still works when the app redirects to
`https://app.example.com/login/callback`. Under `exact` it does not, the full
callback URL has to be registered.

`redirect_uri` not being in the cf manifest does not clear you. The clients that
break mostly live in the UAA database (operator-created, SSO, service-broker
clients, apps using the authorization_code flow), not the manifest.

## Step 0: find the real UAA URL and confirm it resolves

Do not guess the UAA hostname. `uaac target https://uaa.<wrong-domain>` fails with
`getaddrinfo: Name or service not known`, which is DNS, the name did not resolve.
Derive the real URL from the platform.

If the cf CLI is logged in on the bastion:

```bash
cf curl /v2/info | jq -r '.token_endpoint, .authorization_endpoint'
# newer CF:
cf curl / | jq -r '.links.uaa.href, .links.login.href'
```

Or read it from the deployed manifest:

```bash
bosh -d <env>-cf manifest | grep -iE 'system_domain|uaa\.url|token_endpoint|login\.url' | sort -u | head
```

Confirm it resolves and is reachable before running uaac:

```bash
getent hosts <uaa-host>            # or: nslookup <uaa-host>
curl -k https://<uaa-host>/info    # JSON back means DNS + TLS + reachability are fine
```

If the bastion cannot reach the external UAA at all (split DNS in the air gap), run
the enumeration from a CF VM, which can reach UAA on its internal route:
`bosh -d <env>-cf ssh uaa/0`, then hit `https://localhost:8443`. Try the correct
external hostname first, the usual cause is just the wrong domain.

## Step 1: enumerate the live UAA clients

```bash
uaac target https://<uaa-host>
# admin client secret comes from Vault/CredHub, not the manifest:
#   safe read <path>/uaa/admin_client_secret
#   or: credhub get -n /.../uaa_admin_client_secret   (cf-deployment var: uaa_admin_client_secret)
uaac token client get admin -s <uaa_admin_client_secret>

# uaac curl prints the request line and response headers before the JSON body, so
# strip to the first { before jq. Without this, jq errors "Invalid numeric literal
# at line 1, column 4" (it is trying to parse the "GET /oauth/..." header line).
uaac curl '/oauth/clients?count=1000' | sed -n '/^{/,$p' \
  | jq -r '.resources[]
      | select(.redirect_uri != null and .redirect_uri != [])
      | select((.authorized_grant_types|index("authorization_code")) or (.authorized_grant_types|index("implicit")))
      | "\(.client_id)\t\(.redirect_uri)"'
```

If uaac's formatting still gets in the way, bypass it and hit the API directly with
the token uaac already holds:

```bash
TOKEN=$(uaac context | awk '/access_token:/{print $2}')
curl -sk "https://<uaa-host>/oauth/clients?count=1000" -H "Authorization: Bearer $TOKEN" \
  | jq -r '.resources[]
      | select(.redirect_uri != null and .redirect_uri != [])
      | select((.authorized_grant_types|index("authorization_code")) or (.authorized_grant_types|index("implicit")))
      | "\(.client_id)\t\(.redirect_uri)"'
```

## Step 2: read the result

Look at each client's redirect URIs for anything that relies on loose matching:

- a wildcard (`*`)
- a base or prefix URL shorter than the real callback path
- a subdomain pattern

If the list is empty, or every entry is already a full exact callback URL, you are
clear. `exact` is safe. Note "not affected" in the upgrade review and proceed.

## Step 3: if some clients rely on loose matching, pick one

Option A (better, permanent): register the full exact callback URLs on those
clients, so they work under `exact`.

Option B (bridge for the CVE upgrade): keep the old behavior with an opsfile, then
fix the clients later and drop the opsfile.

```yaml
# ops/uaa-redirect-legacy.yml
# Bridge only. Keeps UAA on loose redirect-uri matching through the Java4Shell
# upgrade so logins do not break. Remove once the affected clients register exact
# callback URLs. Confirm the uaa instance-group/job name against the deployed
# manifest (standard cf-deployment is instance group `uaa`, job `uaa`).
- type: replace
  path: /instance_groups/name=uaa/jobs/name=uaa/properties/uaa/client/redirect_uri/matching_mode?
  value: legacy
```

Validate the opsfile before Genesis runs:

```bash
printf 'instance_groups:\n- name: uaa\n  jobs:\n  - name: uaa\n    properties: {}\n' \
  | spruce merge --go-patch - ops/uaa-redirect-legacy.yml
```

Expect `matching_mode: legacy` under the uaa job properties in the output.

## BOSH director UAA: not affected, and no enumeration needed

The BOSH director runs its own UAA and also moves to 79.12.0, but the redirect-uri
change does not affect it. You do not need the Step 1 enumeration for the director.

Two reasons:

1. The director UAA's clients (admin, bosh_cli, hm, nats, uaa_admin) all use
   `client_credentials` or `password,refresh_token` grants. None use
   `authorization_code` or `implicit`, so none use redirect_uri. `bosh login` is the
   password grant, it sends username and password straight to the token endpoint with
   no browser redirect.
2. Unlike CF, director UAA clients are declared in bosh-deployment (`uaa.yml`), not
   registered at runtime in a database. So the manifest is the complete, authoritative
   list. There is no hidden runtime client.

Confirm for your specific director (this catches any custom SSO or authorization_code
client layered on via an ops file):

```bash
grep -rinE "redirect|authorization_code|implicit" <your-bosh-env-ops-dir>/
# stock bosh-deployment: no matches, so the director UAA is clear for 79.12.0
```
