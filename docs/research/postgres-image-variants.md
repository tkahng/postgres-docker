# Building Postgres image variants on demand

Researched 2026-12-29 and 2026-12-30. "Tested" means built and run locally on arm64.
The smoke test also passes on amd64, under emulation.

## Decision

One multi-stage `Dockerfile` with a stage per variant, a `docker-bake.hcl` that
lists the valid PG version and variant pairs, and a manually run workflow.

| Variant | PG 18 | PG 19 | Download (PG 18) | On disk (PG 18) | Contents |
|---|---|---|---|---|---|
| `postgis` | yes | no | 228 MiB (Oct 2025 build) | 686 MB (amd64) | The original image: PostGIS, pgvector |
| `geo` | yes | yes | 245 MiB | 760 MB | PostGIS, pgRouting, h3, MobilityDB, pointcloud, ogr_fdw, pgvector |
| `geo-timescale` | yes | no | 260 MiB | 814 MB | `geo` + TimescaleDB Community |

- Docker Hub shows the compressed download size (measured here for amd64), while
  `docker images` shows the unpacked size (measured here for arm64). The old
  `latest` (PG 18, PostGIS, pgvector) is 228 MiB to download and 686 MB on disk.
- `postgis` keeps the original image, with its `18` and `latest` tags, for projects already using it.
- TimescaleDB is separate because it has no PG 19 package.
- pgvector has no variant of its own because it adds under 1 MB.
- Plain Postgres is not built here; the official image covers it.

GitHub's dropdowns cannot depend on each other, so PG 19 + `geo-timescale` can
be selected, but the workflow stops with an error before building.

## How established projects do it

| Project | Approach | Good fit when |
|---|---|---|
| [CloudNativePG][cnpg] | One Dockerfile, stages as variants, Bake matrix | Variants share a base and install from apt |
| [docker-postgis][postgis] | Template that generates a directory per version | Many published versions, each reviewed as a diff |
| [timescaledb-docker][ts] | Alpine, compiled from pinned commits | You need source builds |

This repo follows the first. Docker's guidance supports it: [create reusable
stages][bp] for images with a lot in common, and use a [Bake matrix][matrix] to
fork one target into variants.

`postgis/postgis` lists only `amd64` as a [supported architecture][postgis-readme],
so using it directly would lose arm64.

## The original setup compared

"Before" is commit da3034a.

| Practice | Before | Now |
|---|---|---|
| Official base image, PGDG packages, amd64 + arm64 | Yes | Yes |
| Selectable variant | PG version only | PG version and variant |
| Only necessary packages ([Docker][bp]) | Second server installed (bug 1) | Fixed, and tested for |
| Unambiguous tags | Every build overwrote `latest` (bug 2) | `<pg>-<variant>` plus a dated tag |
| Pinned Debian release | Floating | `trixie` |
| Test before push ([Docker][bp]) | No | Smoke test |
| Regular rebuilds ([Docker][bp]) | Manual | Still manual, by choice |

### Bug 1 (fixed): the PG 17 image contained a PG 19 server

Building the old Dockerfile with its default of 17 left both `17` and `19` in
`/usr/lib/postgresql`, because the unversioned `postgresql-contrib` package
follows the newest major. It was unnecessary: `postgresql-17` already provides
`postgresql-contrib-17`. Removing it took that image from 792 MB to 737 MB, and
contrib modules such as `pg_trgm` were still there.

### Bug 2 (fixed): a push to `main` would move `latest` back to 17

On 2026-12-29 `latest` on Docker Hub matched `18`. A push to `main` had no
version input, so the old workflow would have built 17 and tagged it `latest`.
Pushes no longer build anything, and only the PG 18 `postgis` variant moves `latest`.

## Extensions

The `geo` variants start from a `base` stage with hypopg, pgtap, `pg_stat_statements`
(enabled by default) and `auto_explain`. On top of that, all of these passed `CREATE EXTENSION` together in one database.

| Extension | Use | Packaged for PG |
|---|---|---|
| PostGIS 3.7.1 | Geometry, raster, topology, 3D (SFCGAL) | 18, 19 |
| MobilityDB 1.3.3 | Trajectories | 18, 19 |
| pgRouting 4.1.0 | Network routing | 18, 19 |
| h3 4.2.3 | Hexagonal grid indexing | 18, 19 |
| pointcloud 1.2.5 | LiDAR | 18, 19 |
| ogr_fdw 1.1 | Query GIS files as tables | 18, 19 |
| pgvector 1.0.0 | Embedding similarity search | 18, 19 |
| TimescaleDB 2.32.3 | Time-series storage | 18 |

Sources: the [PGDG][pgdg] and [Timescale][tsapt] apt indexes for trixie.
Considered and left out: `pgaudit` (access logging), `pgsphere` and `q3c` (sky
coordinates). All three are packaged for both versions.

### TimescaleDB edition

The PGDG build is [Apache-only][tsrules] and lacks columnstore compression,
continuous aggregates and retention policies ([comparison][editions]). This repo
uses the Community build from Timescale's apt repo. Its license allows free
self-hosting and distributing unmodified copies, but not selling it as a service.

### TimescaleDB size

Timescale's package bundles the libraries of every version from 2.23.0 to
2.32.3: 542 MB, of which the current version needs 20 MB. The image keeps only
the current one, which took it from 1.36 GB to 814 MB on disk.

Tested by opening a 2.32.2 database in the trimmed 2.32.3 image: queries failed
with a missing library, `ALTER EXTENSION timescaledb UPDATE` succeeded, and all
rows were then readable. With 2.32.2 kept in the image, queries worked before
the update too. This was one small hypertable and one patch version apart.

## TimescaleDB and MobilityDB

Both deal with time and location, but they do different jobs.

| | TimescaleDB | MobilityDB |
|---|---|---|
| Adds | Partitioning, compression, rollups, retention | Trajectory types and functions |
| One row is | One position report | One complete trip |
| Good at | Heavy ingest, last known location, time buckets | Position at any moment, closest approach, time in a zone |
| Weak at | Knows nothing about motion between reports | Heavy ingest and managing old data |

Tested with two tracks that cross paths, each reporting every 10 minutes and
never at the same moment:

| Method | Closest distance |
|---|---|
| Raw reports within 5 minutes of each other | 0 m |
| MobilityDB, interpolating between reports | 353.6 m |

The raw comparison is misleading: both tracks passed through the same point, but
5 minutes apart. MobilityDB assumes straight-line, constant-speed movement
between reports, so its answer is only as good as the reporting interval.

They combine well. Keep raw reports in a hypertable and build trips from them:

```sql
CREATE TABLE trips AS
SELECT track_id, tgeompointSeq(array_agg(tgeompoint(geom, time) ORDER BY time)) AS trip
FROM positions GROUP BY track_id;

-- Closest approach in metres, and when the tracks were within 1 km
SELECT a.trip |=| b.trip, whenTrue(tDwithin(a.trip, b.trip, 1000))
FROM trips a, trips b WHERE a.track_id = 1 AND b.track_id = 2;
```

Overlap does exist for simple "where was it at time X" questions, and PostGIS has
some [trajectory functions][traj] itself. MobilityDB stays in the image because it
adds only about 7 MB on top of PostGIS and is off until enabled.

## Migration notes

- `18` and `latest` move only when `postgis` is published. `17` stays on Docker Hub but is no longer updated.
- From PG 18 the volume mount moves from `/var/lib/postgresql/data` to
  `/var/lib/postgresql` ([docs][pgdocs]).
- Changing Debian release changes glibc, which can
  [corrupt text indexes][postgis-readme] on existing data. Dump and restore instead.
- Preload settings are only written to new data directories.
- Tested: the old `tkahng/postgres:18` volume (18.0, PostGIS 3.6.0) opened in
  `18-geo-timescale` (18.7), and PostGIS upgraded to 3.7.1. TimescaleDB needed
  `shared_preload_libraries` set by hand first.
- Tested: `19-geo` refuses to start on a PG 18 volume, and the data was still
  intact when opened with 18 again.
- Each platform is built and smoke-tested on its [own native runner][multi]. Tags
  are only moved once both pass. `postgis/postgis` itself is published for amd64 only.

[cnpg]: https://github.com/cloudnative-pg/postgres-containers/blob/main/docker-bake.hcl
[postgis]: https://github.com/postgis/docker-postgis/blob/master/Dockerfile.template
[postgis-readme]: https://github.com/postgis/docker-postgis/blob/master/README.md
[ts]: https://github.com/timescale/timescaledb-docker/blob/main/Dockerfile
[bp]: https://docs.docker.com/build/building/best-practices/
[matrix]: https://docs.docker.com/build/bake/matrices/
[pgdg]: https://apt.postgresql.org/pub/repos/apt/dists/trixie-pgdg/main/
[tsapt]: https://packagecloud.io/timescale/timescaledb
[tsrules]: https://salsa.debian.org/postgresql/timescaledb/-/blob/master/debian/rules
[editions]: https://www.tigerdata.com/docs/about/latest/timescaledb-editions
[pgdocs]: https://github.com/docker-library/docs/blob/master/postgres/content.md
[multi]: https://docs.docker.com/build/ci/github-actions/multi-platform/
[traj]: https://postgis.net/docs/reference.html#Temporal
