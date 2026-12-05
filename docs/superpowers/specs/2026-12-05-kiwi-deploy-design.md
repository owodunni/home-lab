# Kiwi Deploy Design (draft)

**Date:** 2026-12-05
**Status:** Implemented (`playbooks/kiwi.yml`, runbook `docs/kiwi.md`). Issues 1 and 4 decided; the rest still open.
**Source:** kiwi repo `docs/v2/deploy.md` (V2 deploy guide) and `docs/v2/README.md`.

## Goal

Run Kiwi V2 (crawler, indexer, web, Postgres) from this repo with
`make app service=kiwi`, the same way as every other application. The GPU
worker on the developer's PC stays a manual systemd user unit (not in the
inventory).

## Approach: the mailcow pattern

Kiwi ships its own compose files (`indexer/`, `crawler/`, `web/`), like mailcow.
So, as for mailcow, we do **not** write compose files here. The role:

1. Clones `kiwi_version` (tag, branch or commit) on the controller, builds the
   images there (tag = commit), copies them to each host and `docker load`s them, and copies the
   compose files. No clone on the hosts (decision on issue 4).
2. Templates one `.env` for each project folder it runs on that host (mode 0600).
3. Templates a `docker-compose.override.yml` for each project folder: prod-only
   changes (Postgres service and backup sidecars on the indexer host, image
   names, binds).
4. `community.docker.docker_compose_v2` with `project_src: /opt/kiwi/<project>`.
   Each `migrate` one-shot runs first through `depends_on`.

### Placement (as kiwi's guide asks)

| Group (new) | Host | Runs |
|---|---|---|
| `[kiwi_indexer]` | valen | Postgres 18 + pgvector, `migrate`, `api`, `ui`, `worker-cpu`, pg-dump + restic sidecars |
| `[kiwi_crawler]` | pi-cm5-4 (issue 1) | `migrate`, `app`, `crawl`, `gluetun` |
| `[kiwi_web]` | pi-cm5-4 (issue 1) | `web` |
| `[kiwi:children]` | the three above | carries the shared `group_vars/kiwi/` |

One group per component keeps the one-line-move rule. `playbooks/kiwi.yml` keeps
its Garage play and adds one play per group. `make app service=kiwi` still works.

### Routing (lab convention, not the kiwi guide's 0.0.0.0 binds)

All ports bind loopback. The co-located Traefik routes them with the wildcard cert.
Each name gets an `adguard_rewrites` entry and a blackbox registry entry (the
pre-commit guards enforce both).

| Name | Target | Auth |
|---|---|---|
| `kiwi.jardoole.xyz` | web :3000 | Authentik forward-auth (one user) |
| `kiwi-indexer.jardoole.xyz` | indexer UI :8092 | forward-auth (UI has no auth) |
| `kiwi-crawler.jardoole.xyz` | crawler UI :8091 | forward-auth (drop `KIWI_UI_USER`) |
| `kiwi-api.jardoole.xyz` | indexer API :4000 | bearer tokens (`KIWI_TOKENS`), no forward-auth |

The crawler and the web call `https://kiwi-api.jardoole.xyz`. TLS protects the tokens.

### Postgres (valen)

- `pgvector/pgvector:pg18` added by the indexer override. Data on valen's NVMe
  (`/opt/kiwi/postgres`, mounted at `/var/lib/postgresql`: pg18 moved PGDATA).
- Limits from kiwi `README.md` §5: `mem_limit: 4g`, `shared_buffers=1.5GB`,
  `work_mem=32MB`, `max_connections=40`.
- An init SQL file (`docker-entrypoint-initdb.d`) makes the databases `crawler`
  and `indexer`, roles `crawler`, `indexer`, `indexer_gpu` (`GRANT indexer TO
  indexer_gpu`), and `CREATE EXTENSION vector` in `indexer`. A templated
  `pg_hba.conf` allows each role only its database and its source.
- Published on `0.0.0.0:5432`, gated by a `firewall_rules_kiwi` `scope: docker`
  rule: the crawler host and the GPU PC only.

### Garage

Extend the first play of `playbooks/kiwi.yml` from "one key per bucket, rw" to a
grant list. Generate keys with `scripts/garage-keygen.sh`.

| Key | Bucket | Garage flags |
|---|---|---|
| `kiwi-crawler` | `kiwi-raw` | `--write` (crawler only does PutObject; checked) |
| `kiwi-indexer` | `kiwi-raw` | `--read --write` (delete needs write) |
| `kiwi-indexer` | `kiwi-media` | `--read --write` |
| `kiwi-indexer` | `kiwi-models` | `--read` |
| `kiwi-gpu` | `kiwi-raw`, `kiwi-media` | `--read` |
| `kiwi-gpu` | `kiwi-models` | `--read --write` |

`kiwi-inbox` (existing rw key) stays for the one-time cut-over, then is removed
with `kiwi-thumbs`. No `kiwi-backup` bucket: see issue 6.

### Backups

Lab pattern, not kiwi's own nightly job: a `pg-dump` sidecar per database +
restic to `kiwi-postgres-backup` on Garage, `backups:` manifest
(`type: postgres`) in `group_vars/kiwi_indexer/`, added to
`backup_mirror_buckets`. This gives verify, drill, restore, offsite copy and the
freshness alert. `kiwi-raw`, `kiwi-media`, `kiwi-models` stay un-backed (re-crawl /
re-derive), as kiwi decided.

### Secrets (`group_vars/kiwi/vault.yml`)

Postgres superuser + three role passwords, three Garage key pairs, two API tokens
(`crawler`, `web`), ProtonVPN WireGuard private key, restic password. The GPU PC gets its values by hand from the vault.

## Issues for discussion

1. **No good Pi for the crawler and the web.** `[kiwi]` is `pi-cm5-4`, but it is
   in `[desktop]` (no hardware watchdog) and the Forgejo design gives it to the
   CI runner for isolation: "a box holding no other service's data or
   credentials". Kiwi on it breaks that. pi-cm5-1 is RAM-starved, pi-cm5-3 is the
   house DNS, pi-cm5-2 is taking Forgejo. Options: (a) pi-cm5-2 next to Forgejo
   (it is already in `[ingress]`); (b) pi-cm5-4 and move the runner; (c) all on
   valen (see issue 2). **Decided (2026-12-05): pi-cm5-4**, added to
   `[ingress]`. Still open: where the Forgejo runner goes, or accept both on it.
2. **valen RAM.** Kiwi asks about 8 GB of valen's 16 GB. That budget was written
   with only the arr stack on valen. Since then: Immich (ML 2–4 GB), mailcow
   (ClamAV, MariaDB, SOGo), Garage, Traefik. Measure first (cadvisor/Grafana).
   Levers: Postgres 4 → 2 GB, `worker-cpu` only during backfill, ClamAV off.
3. **iGPU claim does not match the code.** Kiwi says the query text model runs on
   valen's iGPU (OpenVINO). The image installs CPU `onnxruntime` and the compose
   has no `/dev/dri`. Either accept CPU (measure query latency on the N150) or
   add the OpenVINO execution provider + `/dev/dri` + `group_add` (as Immich).
   **Done (2026-12-05): iGPU, with a CPU fallback.** Kiwi: an `openvino` extra
   (the OpenVINO runtime; `onnxruntime-openvino` has no Python 3.14 wheel), the
   image builds with it by default and has the Intel OpenCL driver, and
   `KIWI_TEXT_DEVICE=openvino` runs the text tower on the GPU in fp16. If the
   GPU is not available, kiwi logs a warning and uses the CPU. Here: the
   override gives only `api` `/dev/dri`, the `video`/`render` GIDs
   (`ansible_local.media_gpu`, asserted in `roles/kiwi/tasks/indexer.yml`) and
   `KIWI_TEXT_DEVICE` (`group_vars/kiwi_indexer/main.yml`). Still to do:
   measure p95 and RAM on valen (`docs/kiwi.md`, "Query text model").
4. **Private repo, images built on the host.** The kiwi repo is private, so the
   clone needs a read-only deploy key (vault). Building on the hosts is slow and
   wears the Pi eMMC (`pnpm install` of Node 26). Proposal: kiwi CI builds
   multi-arch images to `ghcr.io` (later the Forgejo registry), tag = commit SHA;
   the override sets `image:` and the hosts only pull. **Decided (2026-12-05):
   the controller builds the images and loads them onto the hosts**
   (`roles/kiwi/tasks/image.yml`). No registry, no deploy key.
5. **Hard-coded valen IP in kiwi compose files.** `extra_hosts` and
   `FIREWALL_OUTBOUND_SUBNETS: 192.168.1.197/32` are literals. **Done here** with
   compose `!override` (docker compose >= 2.24.4). Optional kiwi change: env vars
   (`KIWI_LAN_IP`, `KIWI_OUTBOUND_SUBNETS`), templated here from
   `hostvars[groups['kiwi_indexer'][0]].ansible_host`. On valen the indexer's
   `extra_hosts` pin is not needed (AdGuard split-horizon). Only gluetun needs it.
   Its `DNS_REBINDING_PROTECTION_EXEMPT_HOSTNAMES` must add `kiwi-api.jardoole.xyz`.
6. **Kiwi's own backup job (guide §6.5) duplicates the lab tooling.** Proposal:
   remove §6.5 and the `kiwi-backup` bucket from the kiwi docs; use the lab
   pg-dump + restic sidecars. The lab's pg-dump sidecars use `postgres:16-alpine`;
   Kiwi needs a pg18 client image (`pg_dump` 16 cannot dump an 18 server). Check
   that the `postgres` backup engine accepts a per-service image.
7. **Exposure.** Kiwi's guide binds the API, UIs and web on `0.0.0.0` with no TLS
   and no auth on two UIs. This design uses Traefik + forward-auth instead. Kiwi
   docs change: §6 binds and §8 health URLs.
8. **valen disk and I/O.** Postgres needs about 45 GB on the 240 GB NVMe, which
   already holds Immich's DB, mailcow's MariaDB and all images. valen froze under
   an I/O storm on 2026-07-20; the 4.5M-page backfill and HNSW builds are heavy.
   Check free space; consider `blkio` weight or a lower `maintenance_work_mem`.
9. **GPU PC is outside the inventory.** It needs a fixed LAN IP (DHCP
   reservation) for `pg_hba.conf` and the firewall rule. Is it ever off-LAN
   (WireGuard)? If yes, add the VPN subnet to the rule.
10. **ProtonVPN key.** Reuse qBittorrent's Proton account with a separate
    WireGuard config (one key per gluetun). Pin the gluetun image to the
    version in `group_vars/qbittorrent` (`v3.41.1`); kiwi's compose sets its own.
11. **Cut-over (kiwi guide §9)** runs `make import-mvp` / `copy-mvp-images` on the
    crawler host. Do it once by hand with `docker compose run`. Not automated.

## Kiwi repo changes (proposed)

- Optional: parametrize the valen IP and outbound subnets (issue 5).
- `docs/v2/deploy.md`: loopback binds + Traefik names, backups via home-lab,
  remove `kiwi-backup`, fix the iGPU statement (issues 3, 6, 7).
