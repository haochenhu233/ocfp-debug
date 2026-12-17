# ocfp-debug

Copy-paste command instructions for debugging and patching OCFP Cloud Foundry
environments from the bastion. Each file is one self-contained task.
The blocks are ready to paste. Replace the `<...>` placeholders with your
foundation's values first.

Placeholders used across the files:

- `<env>-cf` : the cf deployment name, for example `my-foundation-cf`
- `<system-domain>` : the CF system domain
- `<noble-vm>` : a VM running on the noble stemcell, for example `diego-cell/0`

These are commands for the air-gapped environment. Nothing here reaches the
internet. Where a command edits a deployment, read what it does before you run it.

## Tasks

- [uaa-redirect-uri-check.md](uaa-redirect-uri-check.md) : check whether the UAA
  79.0.0 exact redirect-uri matching will break logins, and the bridge opsfile if it would.
- [verify-uaa-credhub-upgrade.md](verify-uaa-credhub-upgrade.md) : after the UAA and
  CredHub CVE upgrade, verify it landed, the VMs are healthy, logins work, and the patched JRE is on the VM.
- [system-metrics-noble-patch.md](system-metrics-noble-patch.md) : add `ubuntu-noble`
  to the jammy-only system-metrics and node_exporter addons so they run on noble VMs.
- [yaml-without-yq.md](yaml-without-yq.md) : read and edit YAML on a bastion that has no yq.
- [rebuild-stopped-app-droplet.md](rebuild-stopped-app-droplet.md) : rebuild a stopped
  app's droplet onto a new buildpack without starting it, for DR or standby foundations.
  The script [scs-rebuild-stopped.sh](scs-rebuild-stopped.sh) does this in batch across
  the SCS backing apps, with concurrency and a per-app state check in the log.
