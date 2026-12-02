## mastodon-instance

Dockerized Mastodon for several instances behind a front proxy (or a chain
of proxies), tuned for the Joutsen Bulwark environment: Podman on Linux.
Where there is a choice, open-source projects are preferred: Valkey instead
of Redis and OpenSearch instead of Elasticsearch (which stays available as
an alternative).

`control.sh` uses `podman compose` when Podman is installed; `COMPOSE_CMD`
overrides it, e.g. `COMPOSE_CMD="docker compose" ./control.sh start`.

### Instance configuration

Instance-specific files are not tracked, so `git pull` never touches them:

| File | Content |
|---|---|
| `.env` | `MASTODON_VER` (written by `update`), `SEARCH_BACKEND`; optional `PROXY_BIND` (default `8001`), `POSTGRES_IMAGE` (default `postgres:15-alpine`), `SEARCH_IMAGE` |
| `env/app.env`, `env/db.env`, `env/smtp.env` | Mastodon, database and SMTP settings |
| `docker-compose.local.yml` | optional Compose overrides, applied last |
| `data/`, `backup/` | data and database backups |

`init` creates `.env` and `env/smtp.env` from the `*.example` files; other
commands stop when they are missing.

To put an existing instance directory under git, run in it (keep the
directory name, it is the Compose project name):

```
git init -b master
git remote add origin https://github.com/jhlade/mastodon-instance.git
git fetch origin && git reset origin/master && git branch -u origin/master
```

Then move instance-specific values out of the tracked files that
`git status` lists and run `git checkout -- .`.

### Commands

| `./control.sh …` | |
|---|---|
| `init <domain> <admin> <email>` | create a new instance |
| `start`, `stop`, `restart` | start, stop or restart the instance |
| `backup` | dump PostgreSQL to `backup/YYYY-MM-DD.dump` (never overwrites; `BACKUP_DIR` changes the directory) |
| `update <version> [--defer-post]` | update Mastodon, see below |
| `migrate` | run pending migrations, including post-deployment ones |
| `preflight` | read-only check before an update |
| `search <opensearch\|elasticsearch>` | switch the search backend and rebuild the index |
| `fedcheck [--quiet]` | federation health check, see below |
| `fedreset <domain>` | restart delivery to a server marked unavailable |
| `compose <arguments…>` | pass arguments to Compose |
| `wipe` | remove data and generated configuration (backups stay) |

### Update

`update` pulls the images, backs up PostgreSQL to
`backup/YYYY-MM-DD-HHMMSS-before-<version>.dump`, runs the pre-deployment
migrations, copies the static files, restarts, runs the post-deployment
migrations and deploys the search index. If a step before the restart
fails, the instance keeps running the old version and `.env` is reverted.

`--defer-post` stops before the post-deployment migrations: the new version
can be checked while `./control.sh update <old version>` still goes back.
`./control.sh migrate` finishes the update.

`preflight` reports the running version, pending migrations, signing keys
left in `accounts.private_key`, relays without an account and free space
for the backup.

### Federation health

Mastodon marks a server unavailable after delivery failures on 7 different
days and from then on silently skips it until that server sends something
back. Followers there can miss posts for months.

`./control.sh fedcheck` reports:

- unavailable servers that host followers of local accounts, and whether
  they respond (a responding one needs `fedreset`),
- servers with delivery failures, flagged when they respond but have failed
  on 3 or more days,
- a stale `unavailable_domains` cache,
- Sidekiq processes, queue latency, retries and dead jobs.

It exits with status 1 when a `[ ! ]` line needs action. `--quiet` prints
nothing when all is well, so it fits cron:

```
0 7 * * * cd /srv/mastodon-instance && ./control.sh fedcheck --quiet
```

`./control.sh fedreset <domain>` clears the failure counter, removes the
unavailable mark and refreshes the cache, so delivery restarts at once. If
the server keeps failing, Mastodon marks it again after 7 days.

### Proxy

`conf/nginx.conf` (nginx >= 1.27.3) is a template rendered by the nginx
entrypoint. It resolves `web` and `streaming` at runtime, so the proxy
follows containers whose address changed after a restart.
`conf/apache-front.conf.example` is an example front proxy.

### Version notes

**5.0.0 from 4.7.x** (zero-downtime only from 4.7). The post-deployment
migration `RemovePrivateKeyFromAccounts` drops `accounts.private_key`; after
it, going back to 4.7 means restoring the backup.

1. `./control.sh preflight` shows no `[ ! ]`
2. `./control.sh update v5.0.0 --defer-post`
3. check the web interface, posting, federation, `./control.sh fedcheck`
   and Administration > Server Health
4. `./control.sh migrate`, soon when relays are used (their backfill is a
   post-deployment migration)

Relays are now added by their fediverse handle.

**4.3.0 from 4.2.x:** run
`./control.sh compose run --rm control bin/rails db:encryption:init` first
and put the generated keys into `env/app.env`.
