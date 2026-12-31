#!/usr/bin/env bash
# Usage: scripts/smoke-test.sh <image> <pg_major> <variant>
# Starts the image and creates every extension the variant promises.
set -euo pipefail

image=$1 pg=$2 variant=$3

base=(pg_trgm btree_gist pgcrypto postgres_fdw hypopg pgtap)
geo=("${base[@]}" postgis postgis_raster postgis_topology postgis_sfcgal pgrouting h3 h3_postgis
     mobilitydb pointcloud pointcloud_postgis ogr_fdw vector)
case $variant in
  postgis)       exts=(postgis postgis_raster postgis_topology postgis_sfcgal vector
                       address_standardizer address_standardizer_data_us postgis_tiger_geocoder) ;;
  geo)       exts=("${geo[@]}") ;;
  geo-timescale) exts=(timescaledb "${geo[@]}") ;;
  *) echo "unknown variant: $variant" >&2; exit 2 ;;
esac

cid=$(docker run -d -e POSTGRES_PASSWORD=smoke "$image")
trap 'docker rm -fv "$cid" >/dev/null' EXIT

# -h 127.0.0.1: the entrypoint's temporary init server only listens on the socket.
for _ in $(seq 120); do
  docker exec "$cid" pg_isready -q -h 127.0.0.1 -U postgres && ready=1 && break
  sleep 0.5
done
[[ ${ready:-} ]] || { echo "server did not start" >&2; docker logs "$cid" >&2; exit 1; }

servers=$(docker exec "$cid" ls /usr/lib/postgresql | xargs)
[[ $servers == "$pg" ]] || { echo "expected only server $pg, found: $servers" >&2; exit 1; }

sql() { docker exec -i "$cid" psql -U postgres -v ON_ERROR_STOP=1 -qAt "$@"; }

if [[ $variant == postgis ]]; then
  # The original image must keep stock settings.
  [[ -z $(sql -c "SHOW shared_preload_libraries") ]] || { echo "postgis variant should preload nothing" >&2; exit 1; }
else
  # Base setup: enabled by default in existing and newly created databases.
  sql -c "CREATE DATABASE smoke_new"
  for db in postgres smoke_new; do
    sql -d "$db" -c "SELECT count(*) FROM pg_stat_statements" >/dev/null
  done
  [[ $(sql -c "SHOW auto_explain.log_min_duration") == 1s ]] || { echo "auto_explain is not configured" >&2; exit 1; }
fi

for ext in "${exts[@]}"; do
  sql -c "SET client_min_messages = error" -c "CREATE EXTENSION IF NOT EXISTS $ext CASCADE"
done

if [[ $variant != postgis ]]; then
  # A fresh session whose first call is MobilityDB fails if PostGIS is not preloaded.
  len=$(sql -c "SELECT length(tgeompoint '[Point(0 0)@2026-01-01, Point(3 4)@2026-01-02]')")
  [[ $len == 5 ]] || { echo "MobilityDB returned length $len, expected 5" >&2; exit 1; }
fi

if [[ $variant == geo-timescale ]]; then
  [[ $(sql -c "SHOW timescaledb.license") == timescale ]] || { echo "not the Community Edition" >&2; exit 1; }

  # Last known location per track, from a compressed hypertable with a geometry column.
  last=$(sql <<'SQL'
SET client_min_messages = error;
CREATE TABLE track_points (
  time timestamptz NOT NULL, track_id int NOT NULL, geom geometry(PointZ, 4326) NOT NULL
) WITH (tsdb.hypertable, tsdb.partition_column = 'time', tsdb.segmentby = 'track_id');
CREATE INDEX ON track_points (track_id, time DESC);
INSERT INTO track_points
  SELECT timestamptz '2026-01-01 00:00Z' + n * interval '1 minute', t, ST_SetSRID(ST_MakePoint(t, n / 1000.0, 9000), 4326)
  FROM generate_series(1, 3) t, generate_series(1, 20000) n;
DO $$ DECLARE c regclass; BEGIN
  FOR c IN SELECT show_chunks('track_points') LOOP CALL convert_to_columnstore(c); END LOOP;
END $$;
SELECT string_agg(track_id || ':' || ST_Y(geom), ' ' ORDER BY track_id)
FROM (SELECT DISTINCT ON (track_id) track_id, geom FROM track_points ORDER BY track_id, time DESC) latest;
SQL
  )
  [[ $last == "1:20 2:20 3:20" ]] || { echo "last known location query returned: $last" >&2; exit 1; }
fi

echo "OK $image: $(sql -c "SELECT string_agg(extname || ' ' || extversion, ', ' ORDER BY extname) FROM pg_extension")"
