# Read and edit YAML on a bastion that has no yq

On a Genesis/BOSH bastion you do not need yq. `bosh` and `spruce` are already there
and both read and write YAML, and `jq` is usually present too.

## Read a value (closest yq replacement): bosh int --path

```bash
bosh int ops/system-metrics-noble.yml --path /0/value
bosh int <(bosh -d <env>-cf manifest) --path /addons/name=loggr-system-metrics-agent/include/stemcell
```

It uses the same `name=X` array selector as go-patch, so paths you already know carry
over. From a pipe, use `/dev/stdin`:

```bash
bosh -d <env>-cf manifest | bosh int /dev/stdin --path /releases/name=uaa/version
```

## Filter and query like jq: spruce json | jq

```bash
spruce json manifest.yml | jq '.releases[] | select(.name=="credhub") | .version'
bosh -d <env>-cf manifest | spruce json | jq '.addons[].name'
```

## Plain Ruby (always present where BOSH is)

```bash
ruby -ryaml -e 'p YAML.load_file(ARGV[0]).dig("sdk","version")' global.json
ruby -ryaml -rjson -e 'puts JSON.dump(YAML.load($stdin))' < file.yml | jq .
```

## Edit YAML (append or replace): use a go-patch ops file through spruce

Do not reach for yq to edit. Write a go-patch ops file and merge it:

```bash
spruce merge --go-patch base.yml my-ops.yml > merged.yml
```

## If you really need the yq binary in the air gap

Carry the single static binary in through the VDI workflow (download the
`yq_linux_amd64` release binary on the VDI, scp it to the bastion, `chmod +x`).
For everything in this workflow the tools above cover it, so this is rarely needed.
