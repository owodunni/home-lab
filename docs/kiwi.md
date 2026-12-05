# Kiwi (visual search engine)

Kiwi V2: crawler, indexer, web and Postgres. Code in the private `kiwi` repo;
its own deploy guide is `docs/v2/deploy.md` there. This page is the lab side.

Design and open issues: `docs/superpowers/specs/2026-12-05-kiwi-deploy-design.md`.

- Playbook: `playbooks/kiwi.yml` (`make app service=kiwi`, also in the `applications` layer)
- Role: `roles/kiwi/` (`tasks_from: indexer | crawler | web`)
- Config: `group_vars/kiwi/` (shared, vault), `group_vars/kiwi_indexer/`, `group_vars/kiwi_crawler/`
- Groups: `[kiwi_indexer]` -> valen, `[kiwi_crawler]` + `[kiwi_web]` -> pi-cm5-4, parent `[kiwi]`

## Architecture

| Part | Host | Containers | URL |
|---|---|---|---|
| Indexer | valen | `migrate`, `api`, `ui`, `worker-cpu` | `kiwi-api.jardoole.xyz` (tokens), `kiwi-indexer.jardoole.xyz` (forward-auth) |
| Postgres 18 + pgvector | valen | `db` (`:5432` on the LAN), `pg-dump-crawler`, `pg-dump-indexer`, `db-backup` | — |
| Crawler | pi-cm5-4 | `migrate`, `app`, `crawl` (inside `gluetun`), `gluetun` | `kiwi-crawler.jardoole.xyz` (forward-auth) |
| Web | pi-cm5-4 | `web` | `kiwi.jardoole.xyz` (forward-auth) |
| GPU worker | developer PC | systemd user unit (manual) | — |

### How a deploy works

Like mailcow, we run kiwi's own compose files plus a templated
`docker-compose.override.yml` (`/opt/kiwi/<project>/`). Unlike mailcow, the
hosts do not clone the repo:

1. The controller clones the kiwi repo (`kiwi_repo`) into `~/.cache/kiwi/src`
   (once) and checks out `kiwi_version`: a tag, branch or commit. The image
   tag is the commit it resolves to.
2. For each host that does not have the tag yet, the controller runs
   `docker buildx build --platform <host arch>` and copies the image tarball
   to the host, which `docker load`s it.
3. The compose file is copied from the clone; `.env` and the override are
   templated; `docker compose up`. Each `migrate` one-shot runs first.

To deploy a release: set `kiwi_version` in `group_vars/kiwi/main.yml` (tag
or commit; default `main`), then `make app service=kiwi`. For one run without
an edit: `KIWI_VERSION=<tag|branch|commit> make app service=kiwi`. To roll
back: deploy the old ref again (the old image is still on the hosts until the prune timer removes it).
Schema changes are expand/contract (kiwi rule), so one step back is safe.

The controller needs git access to the private kiwi repo (`kiwi_repo`, SSH by
default) and Docker with buildx. valen is amd64, the Pi arm64, so the
controller must emulate the other CPU. On an Apple Silicon Mac, Docker Desktop
already emulates amd64. On a Linux (amd64) controller, register QEMU for arm64,
or the crawler/web builds stop with `exec /bin/sh: exec format error`:

```bash
# Arch/CachyOS: persistent, systemd-binfmt registers it at every boot
sudo pacman -S qemu-user-static qemu-user-static-binfmt
# Other distros (lost at reboot):
docker run --privileged --rm tonistiigi/binfmt --install arm64
```

Check: `ls /proc/sys/fs/binfmt_misc/qemu-aarch64` must exist.

### Query text model (iGPU)

The indexer `api` runs the query text model (SigLIP 2 text tower) on valen's
Intel iGPU with OpenVINO, fp16. The override gives `api` `/dev/dri`, the
host's `video`/`render` GIDs (facts from `playbooks/gpu-drivers.yml`, system
layer) and `KIWI_TEXT_DEVICE=openvino`. Values: `kiwi_text_device` and
`kiwi_igpu_*` in `group_vars/kiwi_indexer/main.yml`. The iGPU is shared with
Jellyfin and Immich.

- **Check:** `docker compose logs api | grep "text model"` in
  `/opt/kiwi/indexer`. Expect `OpenVINO GPU, fp16`. A warning `OpenVINO GPU is
  not available ... using the CPU` means the container cannot open the GPU:
  search still works, but slower.
- **Measure:** `docker compose run --rm --no-deps api bench text` (add
  `--n 200` for more queries). It prints the load time, the first query and
  p50/p95 of warm queries. Target: search p95 under 500 ms.
- **Back to the CPU:** set `kiwi_text_device: "cpu"` and
  `make app service=kiwi`. No image change.

## First deploy

1. **Secrets.** Run `scripts/kiwi-vault-gen.sh` (`--dry-run` lists what is
   missing). It adds every missing `vault_kiwi_*` secret to
   `group_vars/kiwi/vault.yml`, encrypted, and keeps the values that exist.
   It asks for the one it cannot generate: the PrivateKey of a new ProtonVPN
   WireGuard config (server SE#402, or change `kiwi_wireguard_*` in
   `group_vars/kiwi_crawler/main.yml`). Safe to run again. Commit the vault.
2. **DNS.** The router needs an A-record `pi4.jardoole.xyz` for pi-cm5-4 (the
   AdGuard rewrites point at it). Then `make app service=adguard`.
3. **Ingress on pi-cm5-4.** It is new in `[ingress]`: `make ingress`.
4. **Authentik.** Three proxy providers + applications in forward-auth
   (domain level) mode, assigned to the embedded outpost, for `kiwi`,
   `kiwi-indexer` and `kiwi-crawler` (same steps as the *arr apps,
   `docs/media-stack-migration.md`).
5. **Firewall.** `make security`, before the first deploy. It opens Postgres
   (`:5432`) on valen to the LAN. Without it the crawler `migrate` on
   pi-cm5-4 stops with `CONNECT_TIMEOUT 192.168.1.197:5432` (valen's
   DOCKER-USER chain drops it) and the deploy fails.
6. **Deploy.** `make app service=kiwi`.
   Then monitoring and backups: `uv run ansible-playbook
   playbooks/backup-freshness.yml`, `make monitoring`, `make backup` (offsite
   mirror of `kiwi-postgres-backup`).
7. **GPU worker** (below).
8. **Cut-over from the MVP** (below).

## GPU worker (developer PC)

Not in the inventory. Follow kiwi `docs/v2/deploy.md` §6.4. Values for
`~/.config/kiwi/worker.env`, from the vault:

| Var | Value |
|---|---|
| `KIWI_DATABASE_URL` | `postgresql://indexer_gpu:<vault_kiwi_indexer_gpu_db_password>@192.168.1.197:5432/indexer` |
| `KIWI_S3_ENDPOINT`, `KIWI_S3_REGION` | `https://s3.jardoole.xyz`, `garage` |
| `KIWI_RAW_S3_*`, `KIWI_MEDIA_S3_*`, `KIWI_MODELS_S3_*` | `vault_kiwi_gpu_s3_*` (one key, rights per bucket) |

Postgres accepts `indexer_gpu` only from `kiwi_gpu_db_cidrs`
(`group_vars/kiwi_indexer/main.yml`), today the personal VLAN
`192.168.10.0/24`. Give the PC a DHCP reservation and narrow it.

## Cut-over from the MVP (one time)

kiwi `docs/v2/deploy.md` §9, on pi-cm5-4 in `/opt/kiwi/crawler`:

Put the MVP `crawler.sqlite`, `crawl-rules.json` and `blocklist.json` (from
`kiwi-inbox`) in `/tmp/mvp` on pi-cm5-4 (the blocklist on valen). The image
entrypoints are `pnpm -s` (crawler) and `indexer` (indexer).

1. Right after the first `make app service=kiwi`: `docker compose stop crawl`
   (an empty frontier crawls nothing, so the few seconds do no harm).
2. Import: `docker compose run --rm -v /tmp/mvp:/mvp app import-mvp /mvp/crawler.sqlite /mvp/crawl-rules.json`.
3. Images: `docker compose run --rm -e KIWI_INBOX_S3_ACCESS_KEY=... -e KIWI_INBOX_S3_SECRET_KEY=... app copy-mvp-images`
   (the `kiwi-inbox` key from the vault). Resumable.
4. Blocklist, on valen in `/opt/kiwi/indexer`: `docker compose run --rm -v /tmp/mvp:/mvp api blocklist-import /mvp/blocklist.json`.
5. `docker compose start crawl`.
6. After the check: remove `kiwi-inbox` / `kiwi-thumbs` from `kiwi_garage_keys`
   and `kiwi_garage_grants`, delete the buckets and keys with the `garage`
   CLI, and remove the two MVP key pairs from the vault.

## Backups

`pg_dump` of both databases -> restic -> `kiwi-postgres-backup` on Garage, mirrored
offsite. `kiwi-raw`, `kiwi-media`, `kiwi-models` are not backed up (re-crawl,
re-derive). Use `SERVICE=kiwi_indexer`:

```bash
make verify-backups SERVICE=kiwi_indexer
make drill          SERVICE=kiwi_indexer
make restore-backups SERVICE=kiwi_indexer   # DESTRUCTIVE
```

**Restore:** the restore stops the indexer containers only. The crawler on
pi-cm5-4 also writes to Postgres: run `docker compose stop` in
`/opt/kiwi/crawler` first, and `docker compose start` after.

## Health checks

| Check | Expect |
|---|---|
| `curl https://kiwi-api.jardoole.xyz/v1/health` | `{"ok": true, "db": true}` |
| `docker compose logs gluetun` (pi-cm5-4) | WireGuard up, public IP is the VPN IP |
| `kiwi-indexer.jardoole.xyz` | labelling backlog, oldest waiting work |
