# Build one image:  docker buildx bake pg18-geo-timescale --load
# There is deliberately no "default" target, so a bare `bake` builds nothing.

variable "IMAGE" { default = "tkahng/postgres" }

# Set to e.g. 20261229 to also add a dated tag.
variable "DATE" { default = "" }

# Older TimescaleDB versions to keep for upgrading existing databases, e.g. "2.32.3".
variable "TIMESCALEDB_KEEP_VERSIONS" { default = "" }

target "image" {
  name = "pg${item.pg}-${item.variant}"
  matrix = {
    # The only supported combinations. Anything not listed cannot be built.
    item = [
      # The original image. It alone also gets the plain "18" and "latest" tags.
      { pg = "18", variant = "postgis" },
      { pg = "18", variant = "geo" },
      { pg = "18", variant = "geo-timescale" },
      { pg = "19", variant = "geo" },
      # No timescaledb package for PG 19 yet. Add pg 19 geo-timescale here once there is.
    ]
  }
  target = item.variant
  args = merge(
    { PG_MAJOR = item.pg },
    item.variant == "geo-timescale" ? { TIMESCALEDB_KEEP_VERSIONS = TIMESCALEDB_KEEP_VERSIONS } : {},
  )
  tags = compact([
    "${IMAGE}:${item.pg}-${item.variant}",
    item.variant == "postgis" ? "${IMAGE}:${item.pg}" : "",
    item.variant == "postgis" ? "${IMAGE}:latest" : "",
    DATE != "" ? "${IMAGE}:${item.pg}-${item.variant}-${DATE}" : "",
  ])
}
