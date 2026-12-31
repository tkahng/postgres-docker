# postgres-docker

Personal custom Postgres images, built on demand and published to
[`tkahng/postgres`](https://hub.docker.com/r/tkahng/postgres) for amd64 and arm64.

| Variant | PG 18 | PG 19 | Contents |
|---|---|---|---|
| `postgis` | yes | not built | The original image: PostGIS and pgvector, stock settings. Also tagged `18` and `latest` |
| `geo` | yes | yes | PostGIS (with raster, topology, SFCGAL), pgRouting, h3, MobilityDB, pointcloud, ogr_fdw, pgvector |
| `geo-timescale` | yes | no TimescaleDB package yet | `geo` + TimescaleDB Community Edition ([Timescale License](https://github.com/timescale/timescaledb/blob/main/tsl/LICENSE-TIMESCALE)) |

TimescaleDB and MobilityDB do different jobs. TimescaleDB stores and queries
large volumes of timestamped position reports. MobilityDB turns those reports
into trips, for questions like closest approach or time inside a zone. See the
[comparison](docs/research/postgres-image-variants.md#timescaledb-and-mobilitydb).

The `geo` variants share a common base: `pg_stat_statements` (enabled by default),
`auto_explain` (logs plans of queries over 1 second), hypopg and pgtap. The
extensions that ship with Postgres, such as pg_trgm, btree_gist, pgcrypto and
postgres_fdw, are available too.

For plain Postgres, use the official `postgres:18` image.

Tags are `<pg>-<variant>`, plus a dated `<pg>-<variant>-YYYYMMDD` for pinning.
`18` and `latest` move only when `postgis` is published. `17` is no longer updated.

## Publish an image

Pushing commits builds nothing. Go to **Actions > Build image > Run workflow**, or:

```sh
gh workflow run build-image.yml -f pg_major=18 -f variant=geo-timescale
```

## Build and test locally

```sh
docker buildx bake pg18-geo-timescale --load
scripts/smoke-test.sh tkahng/postgres:18-geo-timescale 18 geo-timescale
```

## Use an image

```sh
docker run -d -e POSTGRES_PASSWORD=secret -p 5432:5432 \
  -v pgdata:/var/lib/postgresql tkahng/postgres:18-geo-timescale
```

- Mount `/var/lib/postgresql`, not `/var/lib/postgresql/data` (changed in PG 18).
- Other extensions are installed but not enabled: run `CREATE EXTENSION postgis;` and so on.

## Upgrade or switch images

Back up first: `docker exec <container> pg_dumpall -U postgres > backup.sql`

**Same PG version (18 to a newer 18, or `geo` to `geo-timescale`):** stop the old
container and start the new image on the same volume. Then, in each database:

```sh
# TimescaleDB must be the first command in a new session, hence -X.
psql -X -U postgres -d mydb -c "ALTER EXTENSION timescaledb UPDATE"
psql -U postgres -d mydb -c "SELECT postgis_extensions_upgrade()"
psql -U postgres -d mydb -c "ALTER EXTENSION vector UPDATE"   # and any others in use
```

Until TimescaleDB is updated, queries fail with `could not access file
"timescaledb-<old version>"`. To avoid that gap, build with
`TIMESCALEDB_KEEP_VERSIONS="<old version>"` (`timescaledb_keep` in the workflow).

An existing volume keeps its old settings. If it came from another variant or
the `postgis` image, set the preloads and restart the container:

```sql
ALTER SYSTEM SET shared_preload_libraries = timescaledb, pg_stat_statements, auto_explain, 'postgis-3';
```

Leave out `timescaledb` for `geo`. To go from `geo-timescale` to `geo`, first
drop the timescaledb extension, which means moving any hypertables out.

**New PG major (18 to 19):** switching the image is not enough; PG 19 refuses to
start on an 18 volume. Start 19 on a new volume and restore a dump into it.

**New Debian release (for example trixie to its successor):** also dump and restore, because text
indexes can break when glibc changes.

## Add a version or variant

Valid combinations are listed in `docker-bake.hcl`. A new variant also needs a
stage in `Dockerfile` (start from `base`), a case in `scripts/smoke-test.sh` and an option in the workflow.
