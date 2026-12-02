
## mastodon-instance
Dockerized Mastodon instance - multiple instances behind master front proxy
(and/or behind cascading proxies). Optimized for Joutsen Bulwark environment
running Podman on Linux.

`control.sh` prefers `podman compose` when Podman is installed. The Compose
implementation can be overridden for any command, for example with
`COMPOSE_CMD="docker compose" ./control.sh start`,
`COMPOSE_CMD=docker-compose ./control.sh start`, or
`COMPOSE_CMD=podman-compose ./control.sh start`.

**Instance configuration:**
Everything specific to one instance stays out of git, so `git pull` updates
the tooling without touching it:

- `.env`: `MASTODON_VER` (written by `update`), `SEARCH_BACKEND`, and
  optionally `PROXY_BIND` (default `8001`), `POSTGRES_IMAGE` (default
  `postgres:15-alpine`) and `SEARCH_IMAGE`; see `.env.example`
- `env/smtp.env` (see `env/smtp.env.example`), `env/app.env`, `env/db.env`
- `docker-compose.local.yml`: optional Compose overrides, applied last
- `data/`, `backup/`

`init` creates `.env` and `env/smtp.env` from the examples; other commands
stop when they are missing.

To put an existing instance directory under git without touching its
configuration or data, run in that directory (keep the directory name: it
is the Compose project name):

```
git init -b master
git remote add origin https://github.com/jhlade/mastodon-instance.git
git fetch origin
git reset origin/master
git branch -u origin/master
```

`git status` then lists the tracked files that differ from the repository.
Move instance-specific values into the files above, then run
`git checkout -- .`.

**Usage:**

- Create a new instance
`./control.sh init <domain.tld> <admin_username> <admin-email>`

- Remove application data and generated configuration (backups are preserved)
`./control.sh wipe`

- Start instance
`./control.sh start`

- Stop instance
`./control.sh stop`

- Back up PostgreSQL
`./control.sh backup`

Backups are written in PostgreSQL custom format to `backup/YYYY-MM-DD.dump`.
The command refuses to overwrite an existing backup. Set `BACKUP_DIR` to use
a different destination.

- Update to specific tag
`./control.sh update <new mastodon version, ie. v4.7.0> [--defer-post]`

The update command pulls the images, backs up PostgreSQL to
`backup/YYYY-MM-DD-HHMMSS-before-<version>.dump`, runs pre-deployment
migrations with `SKIP_POST_DEPLOYMENT_MIGRATIONS=true`, copies the static
files, restarts the application, runs the post-deployment migrations, and
deploys the search index. If a step before the restart fails, the running
services stay on the old version and `MASTODON_VER` in `.env` is reverted.

With `--defer-post` the update stops after the restart and the search index
deployment, so the new version can be checked while a return to the old one
is still possible (`./control.sh update <old version>`). Finish it with
`./control.sh migrate`.

- Run pending database migrations, including post-deployment ones
`./control.sh migrate`

- Check whether the instance is ready for an update (read-only)
`./control.sh preflight`

Reports the running version, pending migrations, an unfinished update,
signing keys left in `accounts.private_key`, relays without a matching
account, and free space for the backup. Exits with status 1 when action is
needed.

- Switch between Elasticsearch and OpenSearch
`./control.sh search <elasticsearch|opensearch>`

The selected search backend is stored as `SEARCH_BACKEND` in `.env`. Both
backends keep their indexes in separate data directories, and the switch
command deploys a fresh index automatically. `SEARCH_IMAGE` can be used to
override the image chosen by either backend.

- Check federation health
`./control.sh fedcheck [--quiet]`

Mastodon marks a server unavailable after delivery failures on 7 different
days and then silently stops delivering to it until that server sends
something back, which can leave followers without posts for months. The check
reports such servers that host followers of local accounts (and tests whether
they actually respond), servers with failures on 3 or more days, a stale
availability cache, and Sidekiq processes, queue latency and retries. It exits
with status 1 when action is needed; `--quiet` prints nothing when all is well,
so it fits cron (run from the instance directory), for example:
`0 7 * * * cd /srv/mastodon-instance && ./control.sh fedcheck --quiet`

- Restart delivery to a server marked unavailable
`./control.sh fedreset <domain>`

- Pass a command to the selected Compose implementation
`./control.sh compose <arguments...>`

**Proxy template (nginx >= 1.27.3):**
`conf/nginx.conf` is rendered by the nginx image entrypoint as a template and
resolves `web` and `streaming` at runtime, so the proxy follows containers
whose address changed after a restart. To apply it on an existing instance run
`./control.sh compose pull nginx-proxy` and `./control.sh restart`.

**Update to 5.0.0 from 4.7.x:**
Zero-downtime updates to 5.0 are supported only from 4.7. The images bundle
Ruby, Node, libvips and FFmpeg; PostgreSQL 15, Valkey 9 and OpenSearch 2 /
Elasticsearch 8 used here meet the 5.0 requirements. No Compose or nginx
change is needed.

The post-deployment migration `RemovePrivateKeyFromAccounts` drops
`accounts.private_key` (signing keys moved to `keypairs` in 4.7). After it
has run, going back to 4.7 means restoring the backup.

1. `./control.sh preflight` must report no `[ ! ]`.
2. `./control.sh update v5.0.0 --defer-post`
3. Check the instance: web interface, posting, federation,
   `./control.sh fedcheck`, Administration > Server Health.
4. `./control.sh migrate` (do not wait long when the instance uses relays:
   their backfill is a post-deployment migration).

Relays are now added by their fediverse handle instead of the inbox URL.

**Update to 4.3.0 from 4.2.x:**
Run
`./control.sh compose run --rm control bin/rails db:encryption:init`

and insert newly generated keys to your `env/app.env` first.
