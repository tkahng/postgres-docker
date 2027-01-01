#!/usr/bin/env bash
# Usage: scripts/migrate.sh <old-container> <new-container> <database>
#
# Copies one database into a new, empty Postgres container: dump, restore, compare
# row counts. Only reads from the old container. Run it on the Docker host.
# The dump is kept in the current directory as a backup.
#
# ALLOW_CONNECTIONS=1 runs even if the old database is in use, for a rehearsal.
set -euo pipefail

[[ $# == 3 ]] || { sed -n '2,8s/^# \{0,1\}//p' "$0" >&2; exit 2; }
old=$1 new=$2 db=$3

die() { echo "ERROR: $*" >&2; exit 1; }
# run <container> <program> [args]: runs a Postgres client as the container's superuser.
run() {
  local c=$1; shift
  # shellcheck disable=SC2016 # expands inside the container
  docker exec -i "$c" sh -c 'p=$1; shift; exec "$p" -U "${POSTGRES_USER:-postgres}" "$@"' sh "$@"
}
sql() { local c=$1 d=$2; shift 2; run "$c" psql -X -d "$d" -v ON_ERROR_STOP=1 -v db="$db" -qAt "$@"; }

# --- Checks: nothing is changed until all of these pass ---

[[ $old != "$new" ]] || die "old and new are the same container"
for c in "$old" "$new"; do
  sql "$c" postgres -c "SELECT 1" >/dev/null || die "cannot query Postgres in container $c"
done
db_exists() { [[ $(sql "$1" postgres <<<"SELECT count(*) FROM pg_database WHERE datname = :'db'") == 1 ]]; }
db_exists "$old" || die "database $db does not exist in $old"

major() { sql "$1" postgres -c "SELECT current_setting('server_version_num')::int / 10000"; }
old_major=$(major "$old") new_major=$(major "$new")
((new_major >= old_major)) || die "cannot go from PG $old_major back to PG $new_major"

busy=$(sql "$old" "$db" -c "SELECT count(*) FROM pg_stat_activity
  WHERE datname = current_database() AND backend_type = 'client backend' AND pid <> pg_backend_pid()")
if [[ $busy != 0 ]]; then
  [[ ${ALLOW_CONNECTIONS:-} == 1 ]] ||
    die "$busy other connection(s) to $db. Stop the app first, or its later writes will be lost (rehearsal: ALLOW_CONNECTIONS=1)"
  echo "WARNING: $busy other connection(s) to $db. Writes made from now on are not copied." >&2
fi

available=$(sql "$new" postgres -c "SELECT name FROM pg_available_extensions")
missing=$(sql "$old" "$db" -c "SELECT extname FROM pg_extension ORDER BY 1" | grep -vxF "$available" | xargs || true)
[[ -z $missing ]] || die "the new image lacks extensions used by $db: $missing"

# A TimescaleDB dump only restores into the same TimescaleDB version.
ts_old=$(sql "$old" "$db" -c "SELECT extversion FROM pg_extension WHERE extname = 'timescaledb'")
if [[ $ts_old ]]; then
  ts_new=$(sql "$new" postgres -c "SELECT default_version FROM pg_available_extensions WHERE name = 'timescaledb'")
  [[ $ts_old == "$ts_new" ]] || die "TimescaleDB is $ts_old in the old database but $ts_new in the new image; update the old one first"
fi

if db_exists "$new"; then
  objects=$(sql "$new" "$db" -c "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = relnamespace
    WHERE nspname !~ '^pg_' AND nspname <> 'information_schema'
      AND NOT EXISTS (SELECT FROM pg_depend WHERE classid = 'pg_class'::regclass AND objid = c.oid AND deptype IN ('e', 'i', 'a'))")
  [[ $objects == 0 ]] || die "database $db in $new is not empty ($objects tables or other objects)"
fi

# --- Copy ---

umask 077
dump="$db-pg$old_major-$(date +%Y%m%d-%H%M%S).dump"
echo "Dumping $db from PG $old_major to $dump"
run "$old" pg_dump -Fc -d "$db" >"$dump"

# Roles the new server lacks, with their passwords and memberships. Existing roles are
# left alone, so the new superuser keeps its own password.
have=$(sql "$new" postgres -c "SELECT quote_ident(rolname) FROM pg_roles")
roles=$(sql "$old" postgres -c "SELECT quote_ident(rolname) FROM pg_roles WHERE rolname !~ '^pg_'" | grep -vxF "$have" || true)
if [[ $roles ]]; then
  echo "Creating roles: ${roles//$'\n'/, }"
  run "$old" pg_dumpall --roles-only | ROLES=$roles awk '
    BEGIN { n = split(ENVIRON["ROLES"], r, "\n") }
    { for (i = 1; i <= n; i++)
        if (index($0, "CREATE ROLE " r[i] ";") == 1 || index($0, "ALTER ROLE " r[i] " ") == 1 ||
            ($0 ~ /^GRANT / && index($0, " TO " r[i] " "))) { sub(/ GRANTED BY .*;$/, ";"); print; next } }
  ' | sql "$new" postgres
fi

db_exists "$new" || sql "$new" postgres <<<'CREATE DATABASE :"db"'

echo "Restoring into PG $new_major"
failed="restore failed. The old database is unchanged. Drop database $db in $new before trying again"
if [[ $ts_old ]]; then
  sql "$new" "$db" -c "SET client_min_messages = error" -c "CREATE EXTENSION IF NOT EXISTS timescaledb" || die "$failed"
  sql "$new" "$db" -c "SELECT timescaledb_pre_restore()" >/dev/null || die "$failed"
fi
run "$new" pg_restore --exit-on-error -d "$db" <"$dump" || die "$failed"
[[ -z $ts_old ]] || sql "$new" "$db" -c "SELECT timescaledb_post_restore()" >/dev/null || die "$failed"

# Owner and per-database settings (ALTER DATABASE ... SET) are only in the --create output,
# ahead of every other object.
run "$new" pg_restore --create --schema-only -f - <"$dump" | awk '
  done || /^(--|\\|SET |SELECT |CREATE DATABASE |$)/ { next }
  /^ALTER (DATABASE|ROLE) / { print; next }
  { done = 1 }
' | sql "$new" postgres || die "$failed"
sql "$new" "$db" -c "SET client_min_messages = error" -c "ANALYZE"

# --- Compare ---

echo "Comparing row counts"
counts() {
  sql "$1" "$db" <<'SQL'
SELECT format('SELECT %L, count(*) FROM %I.%I', format('%I.%I', nspname, relname), nspname, relname)
FROM pg_class c JOIN pg_namespace n ON n.oid = relnamespace
WHERE relkind IN ('r', 'p', 'm') AND nspname !~ '^(pg_|_timescaledb)' AND nspname <> 'information_schema'
  AND NOT EXISTS (SELECT FROM pg_depend WHERE classid = 'pg_class'::regclass AND objid = c.oid AND deptype = 'e')
ORDER BY nspname COLLATE "C", relname COLLATE "C"
\gexec
SQL
}
before=$(counts "$old") after=$(counts "$new")
if [[ $before != "$after" ]]; then
  diff <(echo "$before") <(echo "$after") >&2 || true
  die "row counts differ (< old, > new). Do not switch over"
fi
echo "$after"

[[ -z $(sql "$old" postgres <<<"SELECT datacl FROM pg_database WHERE datname = :'db'") ]] ||
  echo "WARNING: GRANT/REVOKE on the database itself is not copied; reapply it in $new." >&2
echo "OK: $db copied to $new. Point the app at it, and keep $old until you are sure."
