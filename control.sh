#!/usr/bin/bash

set -Eeuo pipefail

_DATA="./data"
_BACKUP_DIR="${BACKUP_DIR:-./backup}"
_PROJECT_ENV="./.env"
_SMTP_ENV="./env/smtp.env"
_LOCAL_COMPOSE="./docker-compose.local.yml"

declare -a _DC
declare -a _COMPOSE_FILES

mi_env_value() {
	local key="$1"
	local value=""

	if [ -f "${_PROJECT_ENV}" ]; then
		value=$(sed -n "s/^${key}=//p" "${_PROJECT_ENV}" | tail -n 1)
		value="${value#\"}"
		value="${value%\"}"
	fi

	printf '%s' "${value}"
}

mi_set_env_value() {
	local key="$1"
	local value="$2"
	local temporary_file

	touch "${_PROJECT_ENV}"
	temporary_file=$(mktemp "${_PROJECT_ENV}.XXXXXX")
	awk -v key="${key}" -v value="${value}" '
		BEGIN { found = 0 }
		index($0, key "=") == 1 {
			if (!found) {
				print key "=" value
				found = 1
			}
			next
		}
		{ print }
		END {
			if (!found) print key "=" value
		}
	' "${_PROJECT_ENV}" > "${temporary_file}"
	mv "${temporary_file}" "${_PROJECT_ENV}"
}

mi_configure_search_backend() {
	local backend="${1:-elasticsearch}"
	local backend_file="./docker-compose.${backend}.yml"

	case "${backend}" in
		elasticsearch|opensearch)
			;;
		*)
			echo "[ ! ] Unsupported search backend: ${backend}" >&2
			echo "      Use elasticsearch or opensearch." >&2
			exit 1
			;;
	esac

	if [ ! -f "${backend_file}" ]; then
		echo "[ ! ] Missing Compose configuration: ${backend_file}" >&2
		exit 1
	fi

	_SEARCH_BACKEND="${backend}"
	_COMPOSE_FILES=(-f ./docker-compose.yml -f "${backend_file}")

	# Untracked instance-specific additions, applied last
	if [ -f "${_LOCAL_COMPOSE}" ]; then
		_COMPOSE_FILES+=(-f "${_LOCAL_COMPOSE}")
	fi
}

# LOCAL CONFIGURATION
# .env and env/smtp.env belong to the instance and are not tracked. init
# creates them from the examples; other commands refuse to run without them,
# so an instance never starts on default settings by mistake.
mi_check_local_config() {
	local command="$1"
	local file

	for file in "${_PROJECT_ENV}" "${_SMTP_ENV}"; do
		[ -f "${file}" ] && continue

		case "${command}" in
			init|prepare)
				mkdir -p "$(dirname "${file}")"
				cp "${file}.example" "${file}"
				chmod 0600 "${file}"
				echo "[ i ] Created ${file} from ${file}.example"
				;;
			*)
				echo "[ ! ] Missing ${file}" >&2
				echo "      Restore the instance's copy, or create it from ${file}.example." >&2
				exit 1
				;;
		esac
	done
}

mi_detect_compose() {
	if [ -n "${COMPOSE_CMD:-}" ]; then
		read -r -a _DC <<< "${COMPOSE_CMD}"

		if ! command -v "${_DC[0]}" >/dev/null 2>&1; then
			echo "[ ! ] Compose command not found: ${_DC[0]}" >&2
			exit 1
		fi

		return
	fi

	# Prefer Podman when present
	if command -v podman >/dev/null 2>&1; then
		_DC=(podman compose)
	elif command -v docker >/dev/null 2>&1; then
		_DC=(docker compose)
	elif command -v docker-compose >/dev/null 2>&1; then
		_DC=(docker-compose)
	elif command -v podman-compose >/dev/null 2>&1; then
		_DC=(podman-compose)
	else
		echo "[ ! ] No Compose implementation found." >&2
		echo "      Install Podman or Docker, or set COMPOSE_CMD explicitly." >&2
		exit 1
	fi
}

dc() {
	"${_DC[@]}" "${_COMPOSE_FILES[@]}" "$@"
}

mi_check_local_config "${1:-}"
mi_detect_compose
mi_configure_search_backend "${SEARCH_BACKEND:-$(mi_env_value SEARCH_BACKEND)}"

# REFRESH NGINX-PROXY (re-resolve web/streaming upstream DNS)
mi_refresh_nginx() {
	echo "[ i ] Restarting nginx-proxy to refresh upstream DNS..."
	dc restart nginx-proxy
}

# START INSTANCE
mi_start() {
	dc up -d
	sleep 10
	mi_refresh_nginx
}

# STOP INSTANCE
mi_stop() {
	dc down
}

# RESTART INSTANCE
mi_restart() {
	dc down
	sleep 5
	dc up -d
	sleep 10
	mi_refresh_nginx
}

# WIPE INSTANCE
mi_wipe() {
	dc down
	rm -rf -- "${_DATA}"
	mkdir -p "${_DATA}" ./env
	touch "${_DATA}/.placeholder"
	: > ./env/app.env
	: > ./env/db.env
	: > ./env/smtp.env
	chmod 0600 ./env/app.env ./env/db.env ./env/smtp.env
	echo "[ i ] Instance data and generated configuration removed."
}

# BACKUP DATABASE
# Optional argument: backup name without extension (default: YYYY-MM-DD).
# Steps end with "|| return 1" because errexit is off when the caller tests
# the result (mi_update_prepare runs inside "if !").
mi_backup_pg() {
	local backup_file="${_BACKUP_DIR}/${1:-$(date +%F)}.dump"
	local temporary_file

	mkdir -p "${_BACKUP_DIR}" || return 1
	chmod 0700 "${_BACKUP_DIR}" || return 1

	if [ -e "${backup_file}" ]; then
		echo "[ ! ] Backup already exists: ${backup_file}" >&2
		return 1
	fi

	temporary_file=$(mktemp "${_BACKUP_DIR}/.mastodon-backup.XXXXXX") || return 1
	echo "[ i ] Backing up PostgreSQL to ${backup_file}..."
	if dc exec -T postgresql sh -c 'pg_dump -Fc -U "$POSTGRES_USER" "$POSTGRES_DB"' > "${temporary_file}"; then
		mv "${temporary_file}" "${backup_file}" || return 1
		echo "[ i ] Backup complete: ${backup_file}"
	else
		rm -f "${temporary_file}"
		return 1
	fi
}

# SWITCH SEARCH BACKEND
mi_search_backend() {
	local backend="$1"

	case "${backend}" in
		elasticsearch|opensearch)
			;;
		*)
			echo "[ ! ] Unsupported search backend: ${backend}" >&2
			echo "      Use elasticsearch or opensearch." >&2
			exit 1
			;;
	esac

	if [ "${backend}" = "${_SEARCH_BACKEND}" ]; then
		echo "[ i ] Search backend is already ${backend}."
		return
	fi

	echo "[ i ] Switching search backend from ${_SEARCH_BACKEND} to ${backend}..."
	dc stop elasticsearch
	mi_set_env_value SEARCH_BACKEND "\"${backend}\""
	mi_configure_search_backend "${backend}"
	mkdir -p "${_DATA}/${backend}"
	dc up -d elasticsearch
	echo "[ i ] Waiting for ${backend}..."
	sleep 20
	dc run --rm control bin/tootctl search deploy
	echo "[ i ] Search backend switched to ${backend}."
}

# UPDATE MASTODON
# Everything before the restart leaves the running services on the old
# version. Pre-deployment migrations are compatible with the old code, so a
# failure here only needs MASTODON_VER reverted (see mi_update).
mi_update_prepare() {
	local version="$1"

	echo "[ i ] Pulling Mastodon ${version}..."
	dc pull web streaming sidekiq control nginx-proxy || return 1
	dc up -d postgresql redis redis-cache elasticsearch || return 1
	sleep 10
	mi_backup_pg "$(date +%F-%H%M%S)-before-${version}" || return 1
	echo "[ i ] Running pre-deployment database migrations..."
	dc run --rm -e SKIP_POST_DEPLOYMENT_MIGRATIONS=true control bundle exec rails db:migrate || return 1
	echo "[ i ] Copying static files..."
	dc run --rm -u root control bash -c "shopt -s extglob
cp -r /mastodon/public/!(system) /web/" || return 1
}

mi_post_migrate() {
	echo "[ i ] Running post-deployment database migrations..."
	dc run --rm control bundle exec rails db:migrate
}

mi_search_deploy() {
	echo "[ i ] Deploying the search index..."
	dc run --rm control bin/tootctl search deploy
}

mi_update() {
	local version="$1"
	local defer_post="${2:-}"
	local previous

	previous=$(mi_env_value MASTODON_VER)
	mi_set_env_value MASTODON_VER "\"${version}\""

	if ! mi_update_prepare "${version}"; then
		mi_set_env_value MASTODON_VER "\"${previous}\""
		echo "[ ! ] Update to ${version} failed; running services were not restarted." >&2
		echo "      MASTODON_VER reverted to ${previous}." >&2
		return 1
	fi

	echo "[ i ] Restarting Mastodon services..."
	dc up -d
	sleep 10
	mi_refresh_nginx

	if [ "${defer_post}" = "--defer-post" ]; then
		mi_search_deploy
		echo "[ i ] Post-deployment migrations deferred. Check the instance, then run:"
		echo "      ./control.sh migrate"
		echo "      Until then you can return with: ./control.sh update ${previous}"
		return
	fi

	mi_post_migrate
	mi_search_deploy
	echo "[ i ] Update complete."
}

# PRE-UPDATE CHECKS (read-only)
# Report what would make the update to v5.0 unsafe: pending migrations, an
# unfinished update, signing keys still in accounts.private_key (v5.0 drops
# the column), relays the v5.0 backfill would delete, and backup space.
# Exits 1 when action is needed.
mi_preflight_rb() {
	cat <<'RUBY'
Rails.logger.level = Logger::WARN

expected = ARGV.first.to_s.delete_prefix("v")
conn = ActiveRecord::Base.lease_connection
scalar = ->(sql) { conn.select_value(sql).to_i }
out = []
report = ->(level, message) { out << "[ #{level} ] #{message}" }

running = Mastodon::Version.to_s
report.call("i", "#{Rails.configuration.x.local_domain}: Mastodon #{running}, PostgreSQL #{conn.select_value("SHOW server_version")}")
if expected.present? && expected != running.sub(/\+.*/, "")
  report.call("!", "MASTODON_VER in .env is v#{expected}, but web runs #{running} -> finish or rerun the last update")
end

pending = ActiveRecord::Base.connection_pool.migration_context.pending_migration_versions
if pending.any?
  report.call("!", "#{pending.size} pending migration(s), oldest #{pending.min} -> ./control.sh migrate")
else
  report.call("i", "all migrations applied")
end

if conn.table_exists?(:keypairs)
  if conn.column_exists?(:accounts, :private_key)
    leftover = scalar.call("SELECT count(*) FROM accounts WHERE private_key IS NOT NULL")
    if leftover.positive?
      report.call("!", "#{leftover} account(s) still keep a signing key in accounts.private_key, which v5.0 deletes -> do not update, investigate first")
    else
      report.call("i", "no signing keys left in accounts.private_key")
    end
  end

  without = scalar.call(<<~SQL)
    SELECT count(*) FROM accounts a
    WHERE a.domain IS NULL
      AND NOT EXISTS (SELECT 1 FROM keypairs k WHERE k.account_id = a.id AND k.private_key IS NOT NULL)
  SQL
  report.call("!", "#{without} local account(s) have no signing key in keypairs") if without.positive?
else
  report.call("!", "table keypairs is missing -> update to v4.7.x first")
end

if conn.table_exists?(:relays)
  relays = scalar.call("SELECT count(*) FROM relays")
  report.call("i", "relays: #{relays} (v5.0 backfills them in a post-deployment migration; do not defer it for long)") if relays.positive?

  not_backfilled = conn.column_exists?(:relays, :account_id) ? "r.account_id IS NULL" : "TRUE"
  conn.select_values(<<~SQL).each do |inbox_url|
    SELECT r.inbox_url FROM relays r
    WHERE #{not_backfilled}
      AND NOT EXISTS (SELECT 1 FROM accounts a WHERE a.inbox_url = r.inbox_url)
  SQL
    report.call("!", "relay #{inbox_url} has no matching account; the v5.0 migration deletes it -> note it and add it again by handle afterwards")
  end
end

if conn.table_exists?(:fasp_providers) && conn.column_exists?(:fasp_providers, :capabilities)
  fasp = scalar.call("SELECT count(*) FROM fasp_providers")
  report.call("i", "#{fasp} FASP provider(s): returning to v4.7 after the v5.0 pre-deployment migrations breaks them") if fasp.positive?
end

puts out
RUBY
}

mi_preflight() {
	local status=0
	local dir="${_BACKUP_DIR}"
	local db_bytes free_kb

	mi_rails_report "$(mi_preflight_rb)" "$(mi_env_value MASTODON_VER)" || status=1

	[ -d "${dir}" ] || dir="."
	if ! db_bytes=$(dc exec -T postgresql sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT pg_database_size(current_database())"'); then
		echo "[ ! ] Could not read the database size"
		return 1
	fi
	free_kb=$(df -Pk "${dir}" | awk 'NR == 2 { print $4 }')

	if [ $((free_kb * 1024)) -lt "${db_bytes}" ]; then
		echo "[ ! ] Backup space: $((free_kb / 1024)) MiB free in ${dir}, database is $((db_bytes / 1048576)) MiB"
		status=1
	else
		echo "[ i ] Backup space: $((free_kb / 1024)) MiB free in ${dir}, database is $((db_bytes / 1048576)) MiB"
	fi

	return "${status}"
}

# FEDERATION HEALTH CHECK
# Mastodon marks a server unavailable after delivery failures on 7 different
# days and then silently skips it until that server sends something back.
# Report such servers that host followers of local accounts, early warnings,
# a stale availability cache and Sidekiq health. Exits 1 when action is needed.
mi_fedcheck_rb() {
	cat <<'RUBY'
require "sidekiq/api"

quiet = ARGV.include?("quiet")
Rails.logger.level = Logger::WARN
(Sidekiq.respond_to?(:default_configuration) ? Sidekiq.default_configuration.logger : Sidekiq.logger).level = Logger::WARN

WARN_DAYS = 3
threshold = DeliveryFailureTracker::FAILURE_THRESHOLDS[:days]
out = []
problems = 0
report = lambda do |level, message|
  problems += 1 if level == "!"
  out << "[ #{level} ] #{message}"
end

def alive?(host)
  Request.new(:get, "https://#{host}/.well-known/nodeinfo").perform do |response|
    [response.code < 500, "HTTP #{response.code}"]
  end
rescue => e
  [false, "#{e.class.name.demodulize}: #{e.message.to_s.lines.first.to_s.strip[0, 80]}"]
end

# Inbox hosts of remote followers of local accounts, with follower counts
follower_ids = Follow.where(target_account_id: Account.local.select(:id)).select(:account_id)
hosts = Account.remote.where(id: follower_ids).pluck(:shared_inbox_url, :inbox_url).filter_map do |shared, inbox|
  url = shared.presence || inbox.presence
  url && (Addressable::URI.parse(url).normalized_host rescue nil)
end.tally

unavailable = UnavailableDomain.pluck(:domain).sort
report.call("i", "#{Rails.configuration.x.local_domain}: followers on #{hosts.size} server(s), #{unavailable.size} server(s) marked unavailable")

cached = Rails.cache.read("unavailable_domains")
if cached && cached.keys.sort != unavailable
  report.call("!", "stale cache unavailable_domains (cache: #{cached.keys.sort.join(", ")}; db: #{unavailable.join(", ")}) -> ./control.sh fedreset <domain>")
end

unavailable.each do |domain|
  next unless hosts.key?(domain)

  ok, detail = alive?(domain)
  if ok
    report.call("!", "#{domain}: marked unavailable, #{hosts[domain]} follower(s) receive nothing, but the server responds (#{detail}) -> ./control.sh fedreset #{domain}")
  else
    report.call("i", "#{domain}: marked unavailable, #{hosts[domain]} follower(s), server down (#{detail})")
  end
end

DeliveryFailureTracker.warning_domains_map(hosts.keys).sort_by { |_, days| -days }.each do |domain, days|
  ok, detail = alive?(domain)
  level = ok && days >= WARN_DAYS ? "!" : "i"
  report.call(level, "#{domain}: delivery failures on #{days}/#{threshold} day(s), #{hosts[domain]} follower(s), server #{ok ? "responds" : "down"} (#{detail})")
end

processes = Sidekiq::ProcessSet.new.size
report.call("!", "no Sidekiq process is running") if processes.zero?
%w(push ingress default).each do |queue|
  latency = Sidekiq::Queue.new(queue).latency
  report.call("!", "Sidekiq queue #{queue} is #{latency.round}s behind") if latency > 600
end
stats = Sidekiq::Stats.new
report.call("i", "Sidekiq: processes=#{processes} enqueued=#{stats.enqueued} retry=#{stats.retry_size} dead=#{stats.dead_size}")
Sidekiq::RetrySet.new.select { |job| job.klass == "ActivityPub::DeliveryWorker" }
  .map { |job| Addressable::URI.parse(job.args[2].to_s).normalized_host rescue "?" }
  .tally.max_by(5) { |_, count| count }
  .each { |host, count| report.call("i", "  retrying #{count} deliveries to #{host}") }

puts out unless quiet && problems.zero?
RUBY
}

# Run a Ruby report in the web container and turn its "[ ! ]" lines into the
# exit status of this function. The script itself exits 0: podman compose
# prints the whole command, script included, whenever it exits non-zero.
mi_rails_report() {
	local output

	output=$(dc exec -T web bin/rails runner "$@") || return
	if [ -n "${output}" ]; then
		printf '%s\n' "${output}"
	fi
	if grep -q '^\[ ! \]' <<< "${output}"; then
		return 1
	fi
}

mi_fedcheck() {
	mi_rails_report "$(mi_fedcheck_rb)" "$@"
}

# RESTART DELIVERY TO A SERVER MARKED UNAVAILABLE
mi_fedreset() {
	dc exec -T web bin/rails runner '
domain = ARGV.first.to_s.downcase
was_unavailable = UnavailableDomain.exists?(domain: domain)
DeliveryFailureTracker.reset!(domain)
Rails.cache.delete("unavailable_domains")
puts "[ i ] #{domain}: #{was_unavailable ? "delivery restarted" : "failure counter cleared"}, availability cache refreshed"
' "$1"
}

# PREPARE INSTANCE
mi_prepare() {

	# structure
	mkdir -p ${_DATA}/{web,postgresql,redis}
	mkdir -p "${_DATA}/${_SEARCH_BACKEND}"
	mkdir -p ${_DATA}/web/{assets,system}
	chown -R 991:991 ${_DATA}/web

	DOMAIN="$1"
	MASTODON_ADMIN_USERNAME="$2"
	MASTODON_ADMIN_EMAIL="$3"

	dc down

	echo "[ i ] Preparing instance ${DOMAIN}..."

	# Create db.env
	touch ./env/db.env
	echo "" > ./env/db.env

	__PG_HOST="postgresql"
	__PG_USER="mastodon"
	__PG_DB="mastodon_production"

	# PostgreSQL
	echo "POSTGRES_USER=$__PG_USER" >> ./env/db.env
	echo "POSTGRES_DB=$__PG_DB" >> ./env/db.env
	# Mastodon DB access
	echo "DB_HOST=$__PG_HOST" >> ./env/db.env
	echo "DB_USER=$__PG_USER" >> ./env/db.env
	echo "DB_NAME=$__PG_DB" >> ./env/db.env
	echo "DB_PORT=5432" >> ./env/db.env
	# Valkey
	echo "REDIS_HOST=redis" >> ./env/db.env
	echo "REDIS_PORT=6379" >> ./env/db.env
	echo "CACHE_REDIS_HOST=redis-cache" >> ./env/db.env
	echo "CACHE_REDIS_PORT=6379" >> ./env/db.env
	# Elasticsearch-compatible search backend
	echo "ES_ENABLED=true" >> ./env/db.env
	echo "ES_HOST=elasticsearch" >> ./env/db.env
	echo "ES_PORT=9200" >> ./env/db.env

	# generate passwords
	__PWD_PG=$( openssl rand -hex 16 )

	echo "POSTGRES_PASSWORD=${__PWD_PG}" >> ./env/db.env
	echo "DB_PASS=${__PWD_PG}" >> ./env/db.env

	[ ! -s ./env/db.env ] && { echo "[ ! ] Failed to create database environment file."; exit 1; }
	echo "[ i ] Database environment file created."

	# secure the file
	chmod 0600 ./env/db.env

	# Create app.env
	touch ./env/app.env
	echo "" > ./env/app.env

	echo "S3_ENABLED=false" >> ./env/app.env
	echo "RAILS_ENV=production" >> ./env/app.env
	echo "NODE_ENV=production" >> ./env/app.env
	echo "LOCAL_DOMAIN=${1}" >> ./env/app.env
	echo "SINGLE_USER_MODE=false" >> ./env/app.env

	# do not serve static files via rails
	echo "RAILS_SERVE_STATIC_FILES=false" >> ./env/app.env
	# instance locale - CZ
	echo "DEFAULT_LOCALE=cs" >> ./env/app.env

	__S_KEY=$( openssl rand -hex 64 )
	__S_OTP=$( openssl rand -hex 64 )

	rm -rf ./tmp
	mkdir -p ./tmp/
	openssl ecparam -name prime256v1 -genkey -noout -out ./tmp/vapid_private_key.pem > /dev/null 2>&1
	openssl ec -in ./tmp/vapid_private_key.pem -pubout -out ./tmp/vapid_public_key.pem > /dev/null 2>&1

	__S_VAP_PUB=$( cat -e ./tmp/vapid_public_key.pem | sed -e "1 d" -e "$ d" | tr -d "\n" )
	__S_VAP_PRI=$( cat -e ./tmp/vapid_private_key.pem | sed -e "1 d" -e "$ d" | tr -d "\n" )

	rm -rf ./tmp

	# Set the application secrets
	echo "SECRET_KEY_BASE=${__S_KEY}" >> ./env/app.env
	echo "OTP_SECRET=${__S_OTP}" >> ./env/app.env
	echo "VAPID_PRIVATE_KEY=${__S_VAP_PRI}" >> ./env/app.env
	echo "VAPID_PUBLIC_KEY=${__S_VAP_PUB}" >> ./env/app.env
	
	# active record secrets
	# TODO - generate actual keys
	echo "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY=" >> ./env/app.env
	echo "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT=" >> ./env/app.env
	echo "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=" >> ./env/app.env
	
	# Trusted proxy in Docker
	echo "TRUSTED_PROXY_IP=127.0.0.1/32,172.16.0.0/12,10.89.0.0/15" >> ./env/app.env

	[ ! -s ./env/app.env ] && { echo "[ ! ] Failed to create application environment file."; exit 1; }
	echo "[ i ] Application environment file created."

	# Secure the file
	chmod 0600 ./env/app.env

	# Copy static files
	echo "[ i ] Copying static files..."
	dc run --rm -u root control bash -c "shopt -s extglob
cp -r /mastodon/public/!(system) /web/"

	# Prepare PostgreSQL database
	dc up -d postgresql redis redis-cache elasticsearch
	echo "[ i ] Waiting for database..."
	sleep 20

	CHECK=${_DATA}/.provisioned

	if [ -f "$CHECK" ]; then
		echo "Provisioning not required"
	else

		dc run --rm control bundle exec rake db:migrate

		dc run --rm control bin/tootctl search deploy
		dc run --rm control bin/tootctl accounts create $MASTODON_ADMIN_USERNAME --email $MASTODON_ADMIN_EMAIL --confirmed --role Owner

		echo "[ i ] Provisioning done. Check env/app.env for additional configuration."
		touch "$CHECK"
	fi

	dc up -d
}

# CONTROL
case "${1:-}" in
  start)
    	mi_start
    ;;
  stop)
		mi_stop
	;;
  restart)
		mi_restart
    ;;
  wipe)
		mi_wipe
	;;
  update)
  		case "$#:${3:-}" in
  			2:|3:--defer-post) mi_update "$2" "${3:-}" ;;
  			*) echo "Usage: $0 update <mastodon version> [--defer-post]"; exit 1 ;;
  		esac
  	;;
  migrate)
		mi_post_migrate
		echo "[ i ] Migrations complete."
	;;
  preflight)
		mi_preflight
	;;
  backup)
  		mi_backup_pg
    ;;
  search)
		[ $# -ne 2 ] && { echo "Usage: $0 search <elasticsearch|opensearch>"; exit 1; }
		mi_search_backend "$2"
    ;;
  fedcheck)
		case "${2:-}" in
			"") mi_fedcheck ;;
			-q|--quiet) mi_fedcheck quiet ;;
			*) echo "Usage: $0 fedcheck [--quiet]"; exit 1 ;;
		esac
	;;
  fedreset)
		[ $# -ne 2 ] && { echo "Usage: $0 fedreset <domain>"; exit 1; }
		mi_fedreset "$2"
	;;
  compose)
		shift
		[ $# -eq 0 ] && { echo "Usage: $0 compose <arguments...>"; exit 1; }
		dc "$@"
    ;;
  init)
        [ $# -ne 4 ] && { echo "Usage: $0 init <my-domain.tld> <admin_username> <admin-email@domain.tld>"; exit 1; }
  		mi_prepare "$2" "$3" "$4"
    ;;  
  prepare)
  		[ $# -ne 4 ] && { echo "Usage: $0 prepare <my-domain.tld> <admin_username> <admin-email@domain.tld>"; exit 1; }
  		mi_prepare "$2" "$3" "$4"
  	;;
  *)
  echo "Usage: $0 {start|stop|restart|wipe|update <mastodon version> [--defer-post]|migrate|preflight|search <elasticsearch|opensearch>|fedcheck [--quiet]|fedreset <domain>|compose <arguments...>|init|backup}"
  exit 1
  ;;
esac

exit 0
