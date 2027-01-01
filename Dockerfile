# syntax=docker/dockerfile:1
# Each stage is one image variant. Valid PG version + variant pairs live in docker-bake.hcl.
ARG PG_MAJOR=18
ARG DEBIAN=trixie

# The original image, published as `18` and `latest`. Kept separate from `base` so that
# its extensions and settings stay as they were for the projects already using it.
FROM postgres:${PG_MAJOR}-${DEBIAN} AS postgis
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      postgis \
      postgresql-$PG_MAJOR-address-standardizer \
      postgresql-$PG_MAJOR-pgvector \
      postgresql-$PG_MAJOR-postgis-3 \
      postgresql-$PG_MAJOR-postgis-3-scripts \
      postgresql-$PG_MAJOR-postgis-tiger-geocoder \
 && rm -rf /var/lib/apt/lists/*

# Shared by the geo variants. Not published on its own.
# Later stages repeat shared_preload_libraries in full because the last line wins.
FROM postgres:${PG_MAJOR}-${DEBIAN} AS base
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates \
      postgresql-$PG_MAJOR-hypopg \
      postgresql-$PG_MAJOR-pgtap \
 && rm -rf /var/lib/apt/lists/* \
 && printf '%s\n' \
      "shared_preload_libraries = 'pg_stat_statements,auto_explain'" \
      "auto_explain.log_min_duration = '1s'" \
      >> /usr/share/postgresql/postgresql.conf.sample
COPY --chmod=644 initdb/ /docker-entrypoint-initdb.d/

FROM base AS geo
# MobilityDB asks for postgis-3 to be preloaded and for the higher lock limit.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      postgresql-$PG_MAJOR-h3 \
      postgresql-$PG_MAJOR-mobilitydb \
      postgresql-$PG_MAJOR-ogr-fdw \
      postgresql-$PG_MAJOR-pgrouting \
      postgresql-$PG_MAJOR-pgvector \
      postgresql-$PG_MAJOR-pointcloud \
      postgresql-$PG_MAJOR-postgis-3 \
      postgresql-$PG_MAJOR-postgis-3-scripts \
 && rm -rf /var/lib/apt/lists/* \
 && printf '%s\n' "shared_preload_libraries = 'pg_stat_statements,auto_explain,postgis-3'" "max_locks_per_transaction = 128" \
      >> /usr/share/postgresql/postgresql.conf.sample

# geo + TimescaleDB Community Edition (Timescale License) from Timescale's own apt repo.
# The package bundles the libraries of every past version (over 500 MB). Only the current
# one is kept, plus any in TIMESCALEDB_KEEP_VERSIONS (space separated, e.g. "2.32.3").
# Without its matching library, a database fails queries until TimescaleDB is updated in it.
FROM geo AS geo-timescale
ARG DEBIAN
ARG TIMESCALEDB_KEEP_VERSIONS=""
ADD --chmod=644 https://packagecloud.io/timescale/timescaledb/gpgkey /etc/apt/keyrings/timescaledb.asc
RUN echo "deb [signed-by=/etc/apt/keyrings/timescaledb.asc] https://packagecloud.io/timescale/timescaledb/debian/ $DEBIAN main" \
      > /etc/apt/sources.list.d/timescaledb.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends timescaledb-2-postgresql-$PG_MAJOR \
 && rm -rf /var/lib/apt/lists/* \
 && lib=$(pg_config --pkglibdir) \
 && current=$(sed -n "s/^default_version *= *'\(.*\)'.*/\1/p" "$(pg_config --sharedir)/extension/timescaledb.control") \
 && mkdir /tmp/keep \
 && for v in $current $TIMESCALEDB_KEEP_VERSIONS; do \
      [ -f "$lib/timescaledb-$v.so" ] || { echo "TimescaleDB $v is not in this package" >&2; exit 1; }; \
      find "$lib" -name "timescaledb-*-$v.so" -exec mv -t /tmp/keep {} +; \
      mv "$lib/timescaledb-$v.so" /tmp/keep/; \
    done \
 && find "$lib" -name 'timescaledb-*[0-9].[0-9]*.so' -delete \
 && mv /tmp/keep/* "$lib/" && rmdir /tmp/keep \
 && echo "shared_preload_libraries = 'timescaledb,pg_stat_statements,auto_explain,postgis-3'" \
      >> /usr/share/postgresql/postgresql.conf.sample
