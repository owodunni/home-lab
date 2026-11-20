# Forgejo Forge + CI Runner Design

**Date:** 2026-11-20
**Status:** Approved, ready for implementation plan
**Author:** Alexander Poole (with Claude)

## Goal

Self-host a GitHub replacement: git hosting, CI, a container registry and a
package registry. [Forgejo](https://forgejo.org/) (v17) covers all four in one
service, and the Forgejo Runner (v13) runs GitHub-Actions-syntax workflows.

Forgejo becomes the **primary home** of the code, starting with this `home-lab`
repo. GitHub becomes a push mirror. The forge is **LAN + WireGuard only**, with
no public route. The CI workload is light: lint/test (this repo's pre-commit)
plus occasional container image builds. CI never deploys.

Why Forgejo (see the research that preceded this spec): about 512 MB RAM,
non-profit governance (Codeberg e.V.), a built-in OCI registry and package
registry, Actions compatibility. GitLab CE needs 4–8 GB and much more upkeep.
Gitea is nearly identical but run by a VC-funded company. A separate Harbor or
Woodpecker adds a second service for no gain at this scale.

## Placement

| Component | Host | Why |
|---|---|---|
| Forgejo + Postgres | **pi-cm5-2** (`[forgejo]`) | Already in `[ingress]` (co-located Traefik, as for Vaultwarden), with about 6 GB RAM free. pi-cm5-1 is RAM-starved (Authentik + monitoring); pi-cm5-3 is the house DNS (AdGuard) and should not share load. |
| Forgejo Runner + DinD | **pi-cm5-4** (`[forgejo_runner]`) | Unused (cadvisor only). A compromised job lands on a box holding no other service's data or credentials. Keeps CI I/O off valen, which froze under an I/O storm on 2026-07-20. |
| Registry / package / Actions blobs | Garage on **valen** (bucket `forgejo`) | Keeps image layers off pi-cm5-2's eMMC (capacity + wear). Same pattern as Loki. |

pi-cm5-4 stays in `[desktop]`, so `host-resilience` (hardware watchdog) skips it.
That's acceptable: a dead runner fails a CI run, it isn't an outage, and
`InstanceDown` still alerts on a dead node.

Both hosts are already in `[services]` (Docker), and pi-cm5-2 is already in
`[ingress]`. No infrastructure group changes.

```
LAN / WireGuard clients
   │ HTTPS 443                         │ SSH 2222
   ▼                                   ▼
pi-cm5-2 ─ Traefik ─► 127.0.0.1:3000 ─ forgejo (+ built-in sshd :2222)
             git.jardoole.xyz            ├─ forgejo-db (postgres:16)
                                         ├─ pg-dump + restic sidecars ─► Garage (backups)
                                         └─ packages/registry/actions blobs ─► Garage bucket `forgejo`
pi-cm5-4 ─ forgejo-runner ─► docker:dind (jobs) ── polls git.jardoole.xyz over HTTPS
```

### Structure (one-line-move convention)

- `hosts.ini`: new groups `[forgejo]` = pi-cm5-2 and `[forgejo_runner]` = pi-cm5-4,
  each with the usual comment block.
- `group_vars/forgejo/{main,vault}.yml` and `group_vars/forgejo_runner/{main,vault}.yml`.
  All config lives here. Roles carry no `defaults/`/`vars/` (repo rule).
- Playbooks `playbooks/forgejo.yml` (`hosts: forgejo`) and
  `playbooks/forgejo-runner.yml` (`hosts: forgejo_runner`), both usable with
  `make app service=<name>`. Roles `roles/forgejo`, `roles/forgejo_runner`.
- `applications.yml` imports `forgejo.yml` then `forgejo-runner.yml`, after the
  existing apps. The runner needs Forgejo up to register.

## Forgejo (pi-cm5-2)

### Compose stack

`/opt/forgejo`, same shape as Vaultwarden:

- `forgejo`: `codeberg.org/forgejo/forgejo:<v17.x pinned>`. HTTP published on
  `127.0.0.1:3000` (Traefik proxies over loopback). Built-in SSH published on
  `0.0.0.0:2222` and gated by the firewall.
- `db`: `postgres:16-alpine`, the same major as the rest of the lab, so the
  pg-dump/restore sidecars are wire-compatible.
- `pg-dump`, `db-backup`, `data-backup`: backup sidecars, copied from Vaultwarden.

`app.ini` is rendered by Ansible from `group_vars/forgejo/main.yml`, with
secrets from `vault.yml` (`vault_forgejo_*`: DB password, `SECRET_KEY`,
`INTERNAL_TOKEN`, `JWT_SECRET`, OIDC client secret, Garage keys, restic
password, break-glass admin password).

### Accounts and SSO (native OIDC against Authentik)

Native OIDC, not forward-auth. Forward-auth would break the git and Docker CLIs
(same reasoning as Vaultwarden and Immich).

- Authentik OAuth2/OIDC provider + application with slug `forgejo`, created in
  the Authentik UI per the `authentik-app` skill. Redirect URI
  `https://git.jardoole.xyz/user/oauth2/authentik/callback`. Access is gated by
  the application binding. The provider must emit the `groups` claim.
- `[service] DISABLE_REGISTRATION = false`, `ALLOW_ONLY_EXTERNAL_REGISTRATION = true`.
- `[oauth2_client] ENABLE_AUTO_REGISTRATION = true`, `USERNAME = preferred_username`,
  `ACCOUNT_LINKING = disabled`. The only way to get an account is a first login
  through Authentik, with no linking-by-email surprises.
- The auth source (name `authentik`) is created by the playbook with
  `forgejo admin auth add-oauth --provider openidConnect … --group-claim-name groups --admin-group "Forgejo Admins"`.
  It's idempotent: list the auth sources, then `add-oauth` if missing,
  otherwise `update-oauth`. Forgejo admin rights follow the Authentik
  `Forgejo Admins` group (same pattern as `Grafana Admins`).
- **Break-glass:** one local admin account, created idempotently by the
  playbook (`forgejo admin user create --admin`, skipped if it exists), with the
  password in `vault_forgejo_admin_password`. It keeps the web UI reachable when
  Authentik is down. Git over SSH keys and access tokens never depend on
  Authentik, so push/pull/CI keep working during an Authentik outage.

### Storage split

| Data | Location | Backed up |
|---|---|---|
| Git repos, LFS, issue attachments, avatars | local `/opt/forgejo/data` (eMMC) | ✅ restic (`data`) |
| Postgres | local Docker volume | ✅ pg_dump → restic (`postgres`) |
| Packages + container registry, Actions logs, Actions artifacts | Garage bucket `forgejo` | ❌ (rebuildable by CI) |

Configured per subsystem: `STORAGE_TYPE = minio` in `[packages]`,
`[storage.actions_log]` and `[actions.artifacts]`, pointing at
`s3.jardoole.xyz`, bucket `forgejo`, `MINIO_USE_SSL = true`,
`MINIO_LOCATION` = Garage's region, `MINIO_CHECKSUM_ALGORITHM = default`. The
global `[storage]` stays `local`. LFS stays local because it's source data, not
build output.

Not backing up the `forgejo` bucket is deliberate, the same call as for the media
library. Mirroring it offsite would also leave unencrypted objects on beelink,
breaking the "beelink never holds plaintext" backup model.

### Registry and Actions

- `[packages] ENABLED = true`. Images are `git.jardoole.xyz/<owner>/<image>`.
  `docker login` uses a Forgejo access token; CI uses the job's automatic token.
- `[actions] ENABLED = true`, `DEFAULT_ACTIONS_URL = https://code.forgejo.org`
  (Forgejo's mirror of common actions, so `actions/checkout` etc. resolve
  without GitHub rate limits).

### Git SSH

Built-in server: `START_SSH_SERVER = true`, `SSH_LISTEN_PORT = 2222`,
`SSH_PORT = 2222`, `SSH_DOMAIN = git.jardoole.xyz`. The host's sshd keeps
port 22. Clone URLs look like `ssh://git@git.jardoole.xyz:2222/<owner>/<repo>.git`.
A `~/.ssh/config` entry hides the port (documented in `docs/forgejo.md`).

### Hardening

`[server] OFFLINE_MODE = true`, `[picture] DISABLE_GRAVATAR = true`,
`[security] INSTALL_LOCK = true` (no web installer). Mail notifications are
disabled for now.

### Push mirror to GitHub

Set up once per repo in the Forgejo UI (Settings → Mirror settings → push, sync
on commit) with a fine-grained GitHub PAT scoped to `owodunni/home-lab`
contents:write, set to the maximum expiry. It's documented in `docs/forgejo.md`,
not automated. Automate it via the API once there are several repos.

## Runner (pi-cm5-4)

### Compose stack

`/opt/forgejo-runner`, following Forgejo's documented DinD layout:

- `dind`: `docker:<pinned>-dind`, privileged,
  `dockerd -H tcp://0.0.0.0:2375 --tls=false`. Reachable **only** on the
  stack's internal compose network, never published. `/var/lib/docker` is a
  named volume, so pulled images and buildx cache survive restarts. Capped at
  `mem_limit: 6g`, `cpus: 3.5`, so a runaway build cannot starve sshd,
  node_exporter or Alloy.
- `runner`: `data.forgejo.org/forgejo/runner:<13.x pinned>`, unprivileged
  (uid 1001), `DOCKER_HOST=tcp://dind:2375`, with `runner-config.yml` rendered
  by Ansible.

Runner config: `runner.capacity: 1` (one job at a time on a 4-core Pi), the
built-in `actions/cache` server enabled, and labels mapping `ubuntu-latest` and
`debian-latest` to `docker://node:22-bookworm` (multi-arch, and has Node for JS
actions). Workflows can override per job with `container:`.

A weekly systemd timer on the host runs
`docker compose exec dind docker system prune -af --filter until=168h` to keep
the DinD volume bounded.

### Registration (offline, IaC)

1. A pre-generated 40-hex secret goes in `vault_forgejo_runner_secret`
   (`group_vars/forgejo_runner/vault.yml`).
2. `forgejo-runner.yml` runs
   `forgejo forgejo-cli actions register --name pi-cm5-4 --secret <secret>`
   inside the Forgejo container, **delegated to `groups['forgejo'][0]`**.
   Rerunning with the same secret is idempotent. The command prints the runner
   UUID.
3. The play writes `server.connections.forgejo.{url, uuid, token}` into
   `runner-config.yml`.

It's an instance-wide runner (no `--scope`), so any repo can use it. The secret
lives only in the runner's group_vars; delegation means no cross-group variable
reads.

### Multi-arch builds

Ansible installs `qemu-user-static` + `binfmt-support` on the host (native
Debian packages: `F`-flagged handlers, persisted across reboots by
systemd-binfmt, visible inside DinD). Workflows use
`docker/setup-buildx-action` and
`docker buildx build --platform linux/arm64,linux/amd64 --push`: arm64 builds
natively, amd64 under emulation (several times slower; acceptable for occasional
images). No `setup-qemu-action` is needed. The same handlers let an
occasional amd64-only action image run.

### Security posture

- Workflows only come from accounts that logged in through Authentik, on a
  LAN-only forge. There are no public fork PRs.
- Privileged DinD means a malicious workflow could own pi-cm5-4. That's accepted
  because the box holds **no vault password, no lab SSH keys and no other
  service's data**, and CI never deploys.
- No inbound ports (no `firewall_rules_forgejo_runner` entries). The runner
  polls Forgejo outbound over HTTPS.
- Runner v13 no longer sends `DOCKER_USERNAME`/`DOCKER_PASSWORD` to arbitrary
  registries. Registry pushes use the job token via `docker/login-action`.

## Integration

### Garage (per the `garage-keys` skill: pre-generated keys, never `garage key create`)

| Bucket | Key | Purpose | Offsite mirror |
|---|---|---|---|
| `forgejo` | RW, Forgejo app | packages, registry, Actions logs/artifacts | ❌ |
| `forgejo-backup` | RW, restic sidecar | pg_dump restic repo | ✅ |
| `forgejo-data-backup` | RW, restic sidecar | data dir restic repo | ✅ |

Add `forgejo-backup` and `forgejo-data-backup` to `backup_mirror_buckets` in
`group_vars/backup_mirror/main.yml`.

### Backups

A `backups:` manifest in `group_vars/forgejo/main.yml`, same shape as
Vaultwarden's:

- `postgres` (`type: postgres`, `compose_service: db-backup`,
  `pg_restore_service: pg-dump`, `dump_file: forgejo.dump`), nightly at
  01:30, `max_age_hours: 30`.
- `data` (`type: restic`, `compose_service: data-backup`,
  `restore_paths: [data]`), nightly at 03:30, `max_age_hours: 27`. The times
  avoid Vaultwarden's 02:00/04:00 jobs on the same eMMC.

Live-snapshotting git repos is consistent enough: the object store is
append-only and refs update atomically, so a restore can at worst miss an
in-flight push, which the pusher's clone and the GitHub mirror still hold.

Also add a `hosts: forgejo` play to `playbooks/backup-freshness.yml`, and add
Forgejo to any all-services list used by `make run-backups` /
`verify-backups`. The runner has nothing to back up.

### DNS

`adguard_rewrites` entry `git.jardoole.xyz` → `pi-cm5-2.jardoole.xyz` in
`group_vars/adguard/main.yml`, then redeploy AdGuard
(`make app service=adguard`). Enforced by `scripts/check-adguard-coverage.py`.

### Ingress

Traefik route `Host(git.jardoole.xyz)` → `127.0.0.1:3000` on pi-cm5-2, using
the same mechanism as Vaultwarden. No forward-auth middleware.

### Firewall

`firewall_rules_forgejo`:

| name | port | proto | from | scope |
|---|---|---|---|---|
| `forgejo-ssh` | 2222 | tcp | `homelab_subnet`, `home_vlan`, `vpn_subnet` | `docker` (Docker-published, so DOCKER-USER) |

HTTPS is already covered by `firewall_rules_ingress` `traefik-https`. The
runner gets no rules. Regenerate `docs/port-inventory.md`
(`scripts/render-port-inventory.py`, drift-guarded).

### Monitoring

- Blackbox: `forgejo: {kind: app, url: "https://git.{{ traefik_domain }}"}` in
  `monitoring_blackbox_services`. Native OIDC means an unauthenticated probe
  reaches the real front page, so it's an honest liveness signal. Enforced by
  `scripts/check-blackbox-coverage.py`.
- Logs: Alloy auto-discovers both stacks' containers. Nothing to add.
- Runner: node_exporter `InstanceDown` on pi-cm5-4. A dead runner process on a
  live host shows up as queued CI jobs. Accepted for a non-critical runner.

### Docs

- `docs/forgejo.md`: first deploy, Authentik app setup, break-glass admin,
  push-mirror setup + PAT rotation reminder, `~/.ssh/config` snippet, registry
  login, the multi-arch smoke test, and the failure-mode table below.
- `CLAUDE.md`: add `forgejo.yml`, `forgejo-runner.yml` and their groups to the
  applications layer row, plus an Application notes bullet.

## Migration of `home-lab`

GitHub `owodunni/home-lab` (public) has 0 issues, no releases, 2 merged PRs and
4 branches, so a plain mirror push carries everything that matters. Forgejo's
GitHub importer is not needed.

1. Log in through Authentik and create the empty repo `<user>/home-lab`
   (private on Forgejo; the public copy is the GitHub mirror).
2. `git push --mirror ssh://git@git.jardoole.xyz:2222/<user>/home-lab.git`.
3. Local clone: `origin` → Forgejo, and keep GitHub as a read-only `github` remote.
4. Add the GitHub push mirror (sync on commit).
5. On GitHub: description "Mirror of git.jardoole.xyz, PRs not accepted here",
   and disable issues and the wiki. The push mirror force-pushes, so anything
   committed directly on GitHub would be overwritten.

**Bootstrap loop:** the repo that rebuilds pi-cm5-2 lives on pi-cm5-2. It's
broken by the GitHub mirror, local clones, and the restic backups (valen +
beelink offsite).

### First workflow: `.forgejo/workflows/precommit.yml`

On `push` and `pull_request`, `runs-on: ubuntu-latest`. Steps: checkout,
install uv, write a **dummy** `vault_passwords/all.txt` (`ansible.cfg`
references it), then `uv run pre-commit run --all-files`.

**Open risk, verify first during implementation:** whether every hook
(ansible-lint, `ansible-playbook --syntax-check`) passes without decrypting the
vault. If one doesn't, stop and decide with the user. **The real vault password
is never given to CI.**

## Verification (success criteria)

The user runs the deploys (per CLAUDE.md, Claude runs only `make precommit` and
read-only ad-hoc checks).

1. `make precommit` green locally, including the blackbox, adguard,
   port-inventory and firewall-ascii guards.
2. SSO: an Authentik-bound user can log in, an unbound user is refused, a
   `Forgejo Admins` member gets the admin panel, and the break-glass admin can
   log in.
3. Git: clone and push over SSH :2222 from the LAN **and** over WireGuard;
   HTTPS clone with a token.
4. Mirror: after a push to Forgejo, `git ls-remote github` shows the same SHA
   within about a minute.
5. CI: the precommit workflow goes green on runner `pi-cm5-4`.
6. Registry: a throwaway repo with `FROM alpine` builds via buildx for
   `linux/arm64,linux/amd64` and pushes. Then `docker manifest inspect` lists
   both architectures, objects appear under `packages/` in the `forgejo`
   bucket, and it pulls from valen and from a Pi. Delete the repo afterwards.
7. Backups: `make run-backups`, `make verify-backups` and `make drill`, each with
   `SERVICE=forgejo`, all green, and beelink's mirror pulls both backup buckets
   (requires beelink reachable; its SSH was timing out on 2026-11-20).
8. Monitoring: the blackbox probe for `git.jardoole.xyz` is up, and the Forgejo
   container logs are visible in Loki.

## Failure modes (accepted)

| Failure | Impact | Recovery |
|---|---|---|
| Authentik down | Web SSO login fails | Break-glass admin; SSH keys and tokens unaffected |
| valen down | Registry, packages, Actions logs/artifacts unavailable; git + web keep working | Wait for valen |
| pi-cm5-2 lost | Forge down | Rebuild from the GitHub mirror / a local clone, then `make restore-backups SERVICE=forgejo` |
| Runner down | CI jobs queue | `make app service=forgejo-runner`; nothing to restore |
| GitHub PAT expires | Push mirror stops (error shown only in Forgejo's UI) | Rotate the PAT; calendar reminder at the PAT's max expiry. No alert, add one if it ever bites. |

## Layer ordering rationale

Forgejo is an application: it consumes ingress (Traefik), service-infra
(Docker, Garage) and auth (Authentik OIDC), so it belongs in `applications`.
The runner follows Forgejo in the same layer because it registers against the
running instance. `backup` (mirroring the new buckets) and `monitoring`
(blackbox probe, freshness) already run after `applications`.

## Out of scope / follow-ups

- CD from CI (CI never holds deploy credentials).
- Automated push-mirror configuration via the API.
- Scraping Forgejo's `/metrics` and a Grafana dashboard.
- Mail notifications via mailcow.
- Image vulnerability scanning or a pull-through cache (Harbor).
- Migrating repos other than `home-lab`.
- An amd64 runner (add one on valen with caps if emulated amd64 builds get too slow).
