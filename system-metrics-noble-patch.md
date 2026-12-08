# Add ubuntu-noble to the jammy-only system-metrics / node_exporter addons

## What this is

cf-deployment's `add-system-metrics-agent.yml` and `experimental/infrastructure-metrics.yml`
pin their addons to `ubuntu-bionic` and `ubuntu-jammy`. On a noble cf VM, the
`loggr-system-metrics-agent` (and `node_exporter`, if used) is therefore not placed,
so Prometheus stops getting those metrics. These overlays append `ubuntu-noble`.

Deliver them as env-level overlays, not edits to the kit or the vendored cf-deployment
files. The cf-genesis-kit applies any `ops/<feature>.yml` whose name is in the env's
`kit.features` list, and it applies them last, after the vendored opsfile has created
the addon. So the `include/stemcell` list exists for the append to land.

## Step 1: write the overlay (heredoc, so no editor inserts tabs or CRLF)

```bash
cat > ops/system-metrics-noble.yml <<'EOF'
# Bridge: cf-deployment's add-system-metrics-agent.yml still pins the addon to
# bionic+jammy, so loggr-system-metrics-agent is not placed on noble cf VMs.
# Append noble until upstream adds it. Applied after the vendored opsfile.
- type: replace
  path: /addons/name=loggr-system-metrics-agent/include/stemcell/-
  value: {os: ubuntu-noble}
EOF
```

Common mistake: the key must be spelled `value`, not `vaule`. A misspelled key
makes go-patch report "Replace operation [0]: Missing value".

## Step 2: wire it into the env

```yaml
kit:
  features:
    - system-metrics-noble   # loads ops/system-metrics-noble.yml
```

## Step 3: validate before Genesis runs

```bash
cat -A ops/system-metrics-noble.yml      # confirm: no ^I (tab), no ^M$ (CRLF), key reads  value:
printf 'addons:\n- name: loggr-system-metrics-agent\n  include:\n    stemcell:\n    - os: ubuntu-jammy\n' \
  | spruce merge --go-patch - ops/system-metrics-noble.yml
```

Expect `ubuntu-noble` added to the stemcell list in the output.

## Step 4: node_exporter sibling (only if Prometheus scrapes node_exporter)

Check first:

```bash
bosh -d <env>-cf manifest | grep -A3 'name=node_exporter'
```

If the addon is present:

```bash
cat > ops/node-exporter-noble.yml <<'EOF'
- type: replace
  path: /addons/name=node_exporter/include/stemcell/-
  value: {os: ubuntu-noble}
EOF
```

Then add `node-exporter-noble` to `kit.features` too.

## Step 5: verify after redeploy

```bash
bosh -d <env>-cf manifest | grep -A6 'loggr-system-metrics-agent' | grep -i noble
bosh -d <env>-cf ssh <noble-vm> -c 'monit summary' | grep -iE 'system-metrics|node_exporter'
```

## Fallback: if the /- append errors in the client's spruce

Replace the whole stemcell list instead of appending to it. Same result, no `/-`.

```yaml
- type: replace
  path: /addons/name=loggr-system-metrics-agent/include/stemcell
  value:
  - {os: ubuntu-bionic}
  - {os: ubuntu-jammy}
  - {os: ubuntu-noble}
```
