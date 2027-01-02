# Changelog

This changelog follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Releases use [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- The server accepts request headers of up to 32,768 bytes each, instead of
  10,000. A longer header still gets a `431` response.
- The Docker images use libvips 8.19.0 for image processing and
  libjpeg-turbo 3.2.2 for JPEG decoding and encoding. Sharp edges in
  enlarged images can look slightly different.

### Security

- The Docker images use Erlang 29.2.1 and Elixir 1.20.5. Erlang fixes four
  problems with certificate checks when the server fetches images over HTTPS.
  - An origin that sent many extra or unordered certificates could keep a CPU
    core busy for minutes
    ([EEF-CVE-2026-123639](https://osv.dev/EEF-CVE-2026-123639)).
  - Limits on which host names a certificate authority may issue certificates
    for weren't fully enforced
    ([EEF-CVE-2026-129343](https://osv.dev/EEF-CVE-2026-129343)).
  - Erlang accepted some older certificates as certificate authorities
    even after the first fix for
    [EEF-CVE-2026-42789](https://osv.dev/EEF-CVE-2026-42789)
    ([follow-up fix](https://www.erlang.org/docs/29/apps/public_key/notes.html#public_key-1-21-8)).
  - A certificate could name a different signature algorithm than the one it
    was signed with. No forged certificates are known
    ([EEF-CVE-2026-130425](https://osv.dev/EEF-CVE-2026-130425)).

  Elixir fixes slow parsing of URLs with a very long port number
  ([EEF-CVE-2026-109821](https://osv.dev/EEF-CVE-2026-109821)). In 0.8.0,
  the server limited request lines to 10,000 bytes and response headers
  from an origin to 256 KiB, bounding the size of source and redirect URLs.

  Both updates also fix issues that vulnerability scanners may flag in
  older images but that have no known effect on the server.
- The server uses `mint` 1.12.2, which fixes two problems in how it fetches
  images from origins:
  - An origin that sent the start of its response a few bytes at a time
    could keep a CPU core busy for minutes
    ([EEF-CVE-2026-134902](https://osv.dev/EEF-CVE-2026-134902)).
  - An origin that repeated the `connection` or `transfer-encoding` header
    thousands of times could keep a CPU core busy for seconds or longer
    ([EEF-CVE-2026-144881](https://osv.dev/EEF-CVE-2026-144881)).

  `mint` 1.12.2 also fixes three HTTP/2 problems
  ([EEF-CVE-2026-140329](https://osv.dev/EEF-CVE-2026-140329),
  [EEF-CVE-2026-142018](https://osv.dev/EEF-CVE-2026-142018),
  [EEF-CVE-2026-143856](https://osv.dev/EEF-CVE-2026-143856)) and a
  certificate check in clients given their own certificate list
  ([EEF-CVE-2026-144982](https://osv.dev/EEF-CVE-2026-144982)). The server
  uses HTTP/1 with origins and the system's certificates, so those didn't
  affect it. Another fix is for slow handling of `content-length` headers
  with thousands of digits
  ([EEF-CVE-2026-155482](https://osv.dev/EEF-CVE-2026-155482)). The server
  drops such a response as soon as its headers arrive, so the effect on
  earlier versions was negligible.
- The server uses `plug` 1.21.0, which fixes uploaded files being readable by
  other users of the machine
  ([EEF-CVE-2026-155471](https://osv.dev/EEF-CVE-2026-155471)). The server
  never stores uploads, so earlier versions weren't exposed, but
  vulnerability scanners flag `plug` 1.20.4.
- The server uses `hpax` 1.1.1, which fixes three problems in HTTP/2 header
  compression
  ([EEF-CVE-2026-129527](https://osv.dev/EEF-CVE-2026-129527),
  [EEF-CVE-2026-139970](https://osv.dev/EEF-CVE-2026-139970),
  [EEF-CVE-2026-144493](https://osv.dev/EEF-CVE-2026-144493)). The server
  uses only HTTP/1, with clients and with origins, so earlier versions
  weren't exposed, but vulnerability scanners flag `hpax` 1.1.0.

## [0.8.0] - 2026-12-02

### Added

- `[url] signature_bytes` sets the shortest signature the server accepts,
  from 16 to 32 bytes (default 32). Signatures of any length from the
  setting up to 32 bytes verify, so lowering it keeps existing URLs
  working. See
  [Shorten signatures](https://github.com/hlindset/image_pipe/blob/v0.8.0/image_pipe/docs/signing-urls.md#shorten-signatures).
- The new
  [`transient`](https://github.com/hlindset/image_pipe/blob/v0.8.0/image_pipe/docs/processing/request.md#transient)
  request option keeps the server from storing the processed image in its
  cache. A copy the cache already has is still served, and the option
  doesn't change the `ETag`.
- `/stats` reports `max_entries`, the most entries the cache keeps, and
  `/metrics` reports it as `image_pipe_cache_max_entries`. It is `null`, and
  left out of `/metrics`, when `[cache] output.bytes_per_inode` is `0`.
- `/stats` reports `disk_inodes_free` and `disk_inodes_total`, the free and
  total inodes of the filesystem that holds the cache's `root`, and
  `/metrics` reports them as `image_pipe_cache_disk_inodes_free` and
  `image_pipe_cache_disk_inodes_total`. Both are `null`, and left out of
  `/metrics`, when `df -i` fails or on a filesystem that reports no inode
  total, such as btrfs.
  See [cache stats](docs/server-deployment.md#cache-stats).

### Changed

- **Breaking:** The `image_pipe.cache.sweep` trace span has a `replaced`
  attribute, entry files that a newer file for the same entry replaced,
  instead of `bodies`. Dashboards and alerts that read `bodies` must read
  `replaced`. `unreadable` now counts each unreadable entry once.
- Uses `image_pipe`
  [0.8.0](https://github.com/hlindset/image_pipe/blob/v0.8.0/image_pipe/CHANGELOG.md).
- The output cache stores each entry as one file, one directory below
  `root`, instead of a `.meta` and a `.body` file two levels down. An entry
  takes one inode instead of two, and the cache uses 256 directories instead
  of up to 65,536. Entries stored by 0.7.0 and earlier miss after the
  upgrade, and the cache's startup scan deletes them, so the cache starts
  empty. Before downgrading, empty the cache's `root`, or the earlier
  version never counts the new entries against `max_size_bytes`.
- The output cache counts each entry's body and metadata together, rounded
  up to whole 4 KiB blocks, against `max_size_bytes`. An entry whose
  metadata fits in 4 KiB counts up to 4 KiB less than before.
- The output cache keeps at most one entry for each 16 KiB of
  `max_size_bytes`, about 61,000 in a 1 GB cache, so that its files don't
  use up the disk's inodes, and evicts the entries least worth keeping to
  store a new one past that. The limit is reached only when the entries
  average less than 16 KiB of disk each. The new
  `[cache] output.bytes_per_inode` sets the 16 KiB. Set it to `0` when
  `output.root` is on XFS, btrfs, or ZFS, which create inodes as they need
  them. See
  [`[cache]`](docs/server-configuration.md#cache).

### Fixed

- Sharpening an image with transparency no longer shifts the alpha of its
  translucent pixels, or their color in flat areas. A uniform image at
  alpha 64 came back one level lower in alpha and up to three levels higher
  in color.
- An output cache whose disk filled before the cache reached
  `max_size_bytes`, for example when the disk ran out of inodes, failed
  every write with `enospc` and evicted nothing. A write that finds the disk
  full now lowers the cap to a tenth below the stored bytes, and the entry
  limit to a tenth below the stored entries, and the cache evicts to them.
  The server logs a warning each time it lowers them, and `/stats` shows
  the lowered `max_bytes` and `max_entries` until restart.

### Security

- The server uses `plug` 1.20.4, which fixes unbounded memory use when
  parsing multipart request bodies
  ([EEF-CVE-2026-120287](https://osv.dev/EEF-CVE-2026-120287)). The server
  never parses request bodies, so earlier versions weren't exposed, but
  vulnerability scanners flag `plug` 1.20.3.

## [0.7.0] - 2026-11-12

### Added

- `[delivery]` sets where slow clients' spool files and downloaded
  originals go (`tmp_dir`) and how much slow clients may hold in memory and
  in spool files (`max_buffered_bytes` and `max_spooled_bytes`). Lower
  `max_spooled_bytes` when `/tmp` is a `tmpfs`, where spool files use
  memory. `/stats` and `/metrics` report the bytes held in memory and in
  spool files.
- `[cache] output.max_remembered_bytes` sets how many bytes of recently
  served bodies of 64 KB or less the cache keeps in memory (64 MB by
  default), and sends a kept body without reading its file. Set it to `0`
  when the cache's `root` is on a `tmpfs`, which already holds the files
  in memory. `/stats` and `/metrics`
  report `remembered_bytes` and `max_remembered_bytes`.
- An S3 source's new `addressing = "virtual_host"` setting requests objects
  from `<bucket>.<endpoint host>` instead of `<endpoint>/<bucket>`, for S3
  Transfer Acceleration and stores that need the bucket name in the host.
  See
  [Use S3 Transfer Acceleration](https://github.com/hlindset/image_pipe/blob/v0.7.0/image_pipe/docs/serving-from-s3.md#use-s3-transfer-acceleration).

### Changed

- Uses `image_pipe`
  [0.7.0](https://github.com/hlindset/image_pipe/blob/v0.7.0/image_pipe/CHANGELOG.md).
- In a container with a memory limit, the defaults of `[cache]
  max_remembered_originals` and `output.max_remembered_entries` are lowered
  to at most one original for each 20 KB of the limit and one entry for each
  50 KB, still at least 10,000 originals and 1,000 entries. Together they
  take at most about 10% of the limit, instead of up to 350 MB whatever the
  limit. A value you set is kept.
- A large JPEG or PNG original from an HTTP or S3 source is decoded once its
  download has finished, instead of while it downloads. The first request
  for a 10.7 MB JPEG took about 790 ms instead of 540 ms from an origin
  sending about 20 MB/s. Requests answered from the cache, originals of 1 MB
  or less, and other formats take as long as before.
- Below 8x, JPEG shrink-on-load leaves the resize at least a 2x reduction,
  as libvips' `thumbnail` does: a 2–4x downscale decodes at full size, and a
  4–8x one shrinks by 2 instead of 4. These downscales are sharper and alias
  less, and take longer, since the decode reads up to four times as many
  pixels. Downscales of 8x and more, and CMYK JPEG sources,
  are unchanged. Output of 2–8x downscales of other JPEGs differs slightly
  from earlier releases.
- A cache hit on a recently served entry no longer checks its body file
  before sending it, which makes such hits faster. A GET whose body file was
  deleted generates the image again, and a body file changed in place is
  sent even if its size changed.
- Requests with the default `keep_copyright = true` take less time when the
  source has EXIF metadata. A 300-pixel-wide JPEG from a camera photo with
  40 KB of EXIF took about 50 ms instead of about 70 ms.
- With `verify = "stat"`, a local file whose stat matches the one recorded
  for its path is checked with one stat call instead of one per directory.
- A JPEG made from an image with an alpha channel is encoded without first
  copying the image in memory. Converting a 24-megapixel PNG with an alpha
  channel to JPEG took about 180 ms instead of 235 ms.
- **Breaking:** `[url] client_presets` refuses a pipeline preset (one with
  several groups) at startup. It answered `400` with any signed URL that had
  group options. Remove pipeline presets from `client_presets`.
- The release no longer keeps idle schedulers for file work spinning
  (`+sbwtdio none` instead of `very_short`). In benchmarks on 2 CPUs with
  one or two concurrent clients, the server used up to 26% less CPU per
  request. Requests per second changed by up to 5% either way, except
  cache hits with two clients, which were 11% faster.
- **Breaking:** The server refuses to start with these settings, which
  never worked as written:
  - An `auth_token` or `[stats] token` with whitespace, which clients can't
    send. Remove the whitespace.
  - A `mount_path` with a `.` or `..` segment, which clients remove before
    sending. Remove the segment.
  - A `bind` or `health_bind` written as a shortened IPv4 address, such as
    `10.0.5`, which was read as `10.0.0.5`. Write all four numbers.

### Removed

- **Breaking:** The `image_pipe.processing.admission` trace span no longer
  has a `continuation` attribute, and its result in traces and logs is never
  `timeout`. Update queries and alerts that read them.

### Fixed

- The startup warmup no longer applies `[processing] request_defaults`, so a
  default watermark or detection gravity isn't fetched or run before the
  server starts listening. A slow watermark origin held the listener closed
  for four fetch timeouts. The warmup also gives up after five seconds and
  logs a warning.
- Requests that each decode a large JPEG or PNG original from a slow origin
  no longer stop image processing. Before, ten such requests at once hung,
  and so did every other request that processed an image.
- Under a `[pool]`, a request no longer holds a slot while its large JPEG or
  PNG original downloads. Before, slow origins could fill the pool.
- Requests to HTTP and S3 origins no longer queue, one at a time across the
  whole server, before using their connection pool. Against a local origin,
  a fetch took about 25% less time.
- A client preset works on a signed URL that names presets in its first
  group: the client's presets apply first and the signed ones after them,
  instead of answering `400` "duplicate option". The client's `preset=`
  segment also no longer counts toward the 64 option segments a URL may
  have.
- A client preset named twice, such as `preset=poster,poster/`, is accepted
  instead of answering `403`. A client preset that isn't in
  `client_presets` logs the reason `client preset not allowed` instead of
  `invalid signature`. The response is still `403` with the body
  `invalid signature`.
- An `unset` in a preset that a later layer writes again counts as never
  written, as the preset docs say: `/preset=nowidth/w=200` with
  `nowidth = "w=unset"` resolves like `/w=200`. Before, the unset still
  removed options that depend on it, such as a default `enlarge`.
- A watermark asset whose origin answers a revalidation with `304` is no
  longer downloaded again in full for the next new variant.
- While an S3 credential provider is failing and no valid credentials are
  held, it is called again at most every five seconds rather than for every
  request.
- When a new original can't be staged in a file (a full or unwritable
  `[delivery] tmp_dir`), requests for other sizes of it share the copy held in memory,
  instead of downloading it again one after another.
- While a cache write larger than 256 MiB (or a twentieth of
  `output.max_size_bytes`, if that's smaller) is in progress, other cache writes are
  stored instead of dropped.
- An image whose embedded ICC profile has a sound header but tag data that
  LittleCMS can't use is served as if it had no profile, instead of failing
  with `415` or `422`.
- With the default `[processing] keep_copyright = true`, an output whose source has no
  copyright or artist no longer carries a 180–190-byte EXIF block. When a
  copyright is kept, the EXIF `ColorSpace` of an sRGB result is sRGB rather
  than Uncalibrated.
- An output that keeps the source's metadata (`meta=keep`, or
  `[processing] strip_metadata = false`) sets an XMP `tiff:Orientation` to `1`, as it
  already did for the EXIF orientation tag. Before, XMP readers such as
  Adobe apps turned the delivered image again.
- When the server's image processing is killed outright, it restarts with
  its cache instead of stopping the server.

### Security

- **Breaking:** A URL may name at most 16 presets, counting each repeat,
  every group, and a client's presets written before `sig=`. A URL with more
  answers `400` before fetching the source. Before, a URL that repeated a
  preset containing an `unset` thousands of times took seconds of CPU, and
  with `client_presets` any client could send one. Combine presets that a
  URL names together into fewer definitions.
- The release bundles Bandit 1.14.1 and ssl_verify_fun 1.1.9, so
  vulnerability scanners no longer flag the image. Neither problem affected
  the server:
  - Bandit's fix is for HTTP/2 request bodies sent as 1-byte frames
    (EEF-CVE-2026-116078). The server serves only HTTP/1.
  - ssl_verify_fun's fix is for wildcard certificates such as
    `f*.example.net` matching `f.evil.example.net` (EEF-CVE-2026-117666).
    Only the trace exporter uses it, and Erlang's own hostname check rejects
    such a certificate first while SNI is on, as it is by default.

## [0.6.0] - 2026-11-02

### Added

- `[url] client_presets` lists presets that a client may add to a signed URL
  by writing `preset=<name>/` in front of its `sig=` segment, so one signed
  URL serves each listed preset.

### Changed

- Uses `image_pipe`
  [0.6.0](https://github.com/hlindset/image_pipe/blob/v0.6.0/image_pipe/CHANGELOG.md).

## [0.5.0] - 2026-10-26

### Added

- An `image_pipe.encode.search.probe.ssimulacra2.reference` trace span times
  how long `autoquality` waits for its comparison image.

### Changed

- Uses `image_pipe`
  [0.5.0](https://github.com/hlindset/image_pipe/blob/v0.5.0/image_pipe/CHANGELOG.md).
- A JPEG, WebP, or AVIF output without alpha that no earlier step copied to
  memory, such as a plain re-encode, a crop, or a resize, is encoded in full
  before the response starts. On Apple Silicon, an 18.7 megapixel JPEG
  re-encode takes 130 ms instead of 200 ms, with half the memory peak, and
  WebP and AVIF outputs of that size take the same time and use 30-40 MB
  less memory. PNG and progressive JPEG outputs still stream. Traces have no
  `image_pipe.transform.materialize` span for these outputs, and
  `image_pipe.encode` covers the whole encode.
- Resizing an image with transparency takes up to 40% less time, and
  EXIF-rotated images are 13-24% faster to resize or crop. Cropping a CMYK
  image, or another one whose ICC profile is converted to sRGB, takes about
  half the time and a third of the memory, and converting a Display P3 photo
  to sRGB takes up to 8% less time. See the
  [`image_pipe` notes](https://github.com/hlindset/image_pipe/blob/v0.5.0/image_pipe/CHANGELOG.md)
  for the numbers.
- An image whose alpha channel is opaque everywhere is encoded without it.
  The pixels don't change, but a PNG output is saved as RGB instead of RGBA,
  or as gray instead of gray with alpha. On an 18.7 megapixel image, PNG
  output encodes 9% faster and is 9% smaller, and AVIF output encodes 7%
  faster.
- PNG output is 15-35% smaller and encodes 7-29% faster. A PNG that isn't a
  palette image is saved at zlib compression 3, with the `paeth` row filter
  unless it is grayscale at `bitdepth` `1`, `2`, or `4`. A
  `png_options.filter` in `[processing]` or in a URL still wins.
- JPEG output is up to 18% smaller, with the same pixels. The encoder
  optimizes the entropy coding for each image, which adds 1 to 4 ms to an
  encode of 1-2 megapixels.
- WebP and AVIF `autoquality` on outputs of up to 6 megapixels is about
  5-10% faster, with the same output.
- A hit on a recently served cache entry is about 11% faster for a `GET` and
  8% faster for a `HEAD`. Each entry that `[cache.output]
  max_remembered_entries` keeps in memory takes about 1.1 KB instead of
  1.8 KB.
- A filesystem cache's startup scan is several times faster and uses a
  quarter of the memory. On a 12-core machine, a cache of 1M entries is
  scanned in 3.5 s instead of 19 s, with a memory peak of 0.6 GB instead of
  2.4 GB.
- The startup scan deletes leftover files while it counts the entries, so
  `counting` in [cache stats](docs/server-deployment.md#cache-stats) stays
  `true` until the scan finishes.
- Cache keys are computed differently, so after the upgrade each processed
  image in the cache misses once and is generated again. `ETag`s don't
  change.
- A local file source checks its path for symlinks that leave the root when
  it checks or reads the file, not on every request. A request within a
  fallback lifetime, or for an immutable source, can still be served from
  the cache after a symlink in its path is changed to point outside the
  root.
- With `[telemetry] log_stages`, a failed watermark, transform operation,
  or transform stage logs at `warning`.
- The Docker image gives jemalloc one arena per CPU, counting the container's
  CPU limit, and returns freed memory within about one second instead of ten. A
  burst of large images at four CPUs peaked at about 700 MiB instead of
  1.4 GiB, with the same throughput, and the server held about 130 MiB
  afterwards instead of 215 MiB. A `MALLOC_CONF` you set still replaces these
  settings. See [memory allocator](docs/server-deployment.md#memory-allocator).
- The server allows 262,144 Erlang processes instead of 1,048,576, which
  saves about 10 MiB at startup. Set `ERL_ZFLAGS="+P N"` to raise it. See
  [process limit](docs/server-deployment.md#process-limit).

### Fixed

- A streamed image gives back its `[pool]` turn when its encode ends,
  instead of when the client has read the last byte. The part of the
  response the client hasn't read yet waits in memory, up to 4 MB per
  request, and the rest in files under `/tmp`. The server keeps at most
  about 256 MB in memory and 2 GB in files this way, so `/tmp` needs room
  for a little more than 2 GB. When `/tmp` is a `tmpfs`, as in the examples
  in [running](docs/server-deployment.md#running), those files use memory.
  Before, a few slow clients downloading large images could hold every turn,
  so other requests got `503`, and identical requests waited for the slowest
  client. While the server has room for what the client hasn't read,
  `[pool] processing_timeout` no longer counts the client's download. See
  [slow clients](https://github.com/hlindset/image_pipe/blob/v0.5.0/image_pipe/docs/deployment.md#slow-clients).
- An embedded profile that matches sRGB is used as sRGB even when images
  with other profiles are processed at the same time. Before, such a profile
  could be judged not to match sRGB, and its images were converted through
  the profile on every request until a restart.
- On a CMYK source without a usable embedded ICC profile, colors from the
  request, such as `bg`, `colorize` and `duotone`, come out as requested.
  Before, `pad=5/bg=00ff00` painted `(192, 208, 11)` instead of
  `(0, 255, 0)`, and a progressive blur or several blur groups could crash
  the server.
- An RGB or grayscale source whose embedded ICC profile is for another color
  space, or is damaged, is treated as having no profile. Before, the output
  carried that profile, and request colors such as `bg` could come out wrong
  or return `422`.
- An RGB or grayscale image whose ICC profile only supports the perceptual
  rendering intent, such as a PQ or HLG JPEG XL, is converted through that
  profile. Before, its colors went out unconverted, and `bg` and `colorize`
  returned `422`.
- Identical requests for a processed image share one render while up to
  4,096 other images are processing or waiting for a turn. Before, past 64
  such images, each identical request rendered its own copy.
- The filesystem cache stores an image larger than its limit on unfinished
  writes (256 MiB, or a twentieth of `max_size_bytes` when that is
  smaller) when no other write is
  in progress. Before, it never stored such an image and logged
  `stage_dropped (pending_limit)` each time, so small caches generated large
  images again on every request.
- An HTTP source that redirects to a protocol-relative `Location` on the
  same host, such as `//images.example.com/moved.jpg`, keeps its configured
  `auth`, `aws_sigv4` and headers. Before, the origin usually answered `401`
  or `403`.
- An HTTP or S3 source whose response declares a `Content-Length` over
  `max_body_bytes` fails as soon as the headers arrive.
- A file source and the filesystem cache treat a path under their root that
  follows more than 40 symlinks as unsafe, and a file source request for it
  gets `404`. Before, some symlink loops inside the root hung the request,
  or the cache's startup check, and grew memory without bound.
- The filesystem cache deletes an entry's temporary metadata file when
  writing it fails, such as on a full disk.
- The tracer ends an `image_pipe.http.client` span with an error status when
  a step of the HTTP request raises an exception. Before, the trace lacked
  the span.
- An AVIF whose major brand is a generic HEIF brand, such as `mif1`, with
  `avif` among its compatible brands is detected as AVIF. Before,
  `skip_processing_formats = ["avif"]` didn't pass it through.
- A `src` or `src64` source that isn't valid UTF-8 fails with `400`
  `invalid source` before the source is fetched.
- Logs and traces replace a query part without a value, such as `&token`
  in a source URL or in a request's query string, with `REDACTED`. Before,
  a bare token that an origin authorizes with appeared in `source_url=`, the
  logged path, and traces.

### Security

- The server uses Bandit 1.14.0, which fixes three problems in how it reads
  HTTP/1 requests. The server serves only HTTP/1, so Bandit's HTTP/2 and
  WebSocket fixes don't apply to it.
  - A chunked request body sent as many tiny chunks used many times its size
    in memory (CVE-2026-111101).
  - Malformed chunk extensions and trailer lines allowed request smuggling
    through a proxy in front of the server (CVE-2026-114216).
  - A very long `Content-Length` or port value took quadratic time to parse
    (CVE-2026-113436).

## [0.4.0] - 2026-10-23

### Added

- `[cache] max_remembered_originals` sets how many originals the server
  remembers in memory: a local file's hash, or an origin image's cache
  headers. It defaults to one for each 50 KB of `output.max_size_bytes`, at
  least 10,000 and at most 200,000, and forgets originals that weren't
  used recently first. A remembered file isn't read and hashed again while
  it's unchanged, and the processed images of a remembered origin image are
  served without downloading it again. Each takes about 1 KB for a local
  file and about 1.4 KB for an image from an origin. See
  [`[cache]`](docs/server-configuration.md#cache).
- `[cache.output] max_remembered_entries` sets how many recently served
  entries the cache keeps in memory, so a repeated hit reads only the body
  file. It defaults to one for each 50 KB of `max_size_bytes`, at least
  1,000 and at most 50,000, about 1.8 KB each.
- `GET /stats` (JSON) and `GET /metrics` (Prometheus text) report each
  cache's size, hits, misses, failed reads and writes, entries kept in
  memory, and free disk space,
  or that another replica owns its root, and how many originals the server
  remembers. The disk space is read every 15 seconds, and both
  endpoints report how many seconds ago it was read. A cache that doesn't
  answer within a second has `"available": false`. Turn them on with
  `[stats] enabled = true` and a `[stats] token` of at least 32 characters
  that requests send as a bearer token. See
  [cache stats](docs/server-deployment.md#cache-stats).
- `[server] health_bind` sets the address the `health_port` listener binds
  to, such as an internal one. It defaults to `bind`. See
  [health and shutdown](docs/server-deployment.md#health-and-shutdown).
- With `[telemetry] log_requests`, a request without a valid
  `[server] auth_token` logs its `401` at `warning`, and a request outside
  `mount_path` logs its `404` at `info`, each with the method, path, status,
  and duration. Before, the server logged neither.
- `[processing] max_search_pixels` limits the pixels that `autoquality` and
  `max-bytes` encode in one request, `100000000` by default, and
  `"infinity"` turns it off. A search stops early when the next quality
  would pass it, so a 40-megapixel AVIF or WebP result tries two qualities,
  where it could encode up to 11 times. With `[telemetry] log_stages`, the
  encode search's line says `pixel-limited` and logs at `warning` when the
  limit stopped a search. See
  [`[processing]`](docs/server-configuration.md#processing).
- HTTP and S3 sources take `pool_size`, the maximum number of open
  connections to each origin address or S3 endpoint. It defaults to `50`,
  the limit that applied before. Over HTTP/1.1, raise it when more downloads
  from one origin run at once, so they don't wait for a free connection and
  fail with `504` after `pool_timeout`. See
  [`[sources.<name>]`](docs/server-configuration.md#sources-name).
- The `X-ImagePipe-Source-Progressive` debug header says whether a JPEG
  original is progressive.

### Changed

- Uses `image_pipe`
  [0.4.0](https://github.com/hlindset/image_pipe/blob/v0.4.0/image_pipe/CHANGELOG.md).
- **Breaking:** `[cache] storage_inputs` is now `[cache] vary_on`. Rename it
  in `config.toml`.
- **Breaking:** Without `[url] keys`, the server doesn't start unless
  `[url] allow_unsigned = true`, and with that setting it logs a warning at
  startup. Serve public traffic with signed URLs, and set `allow_unsigned`
  only for a server that nothing outside a private network can reach. See
  [`[url]`](docs/server-configuration.md#url).
- **Breaking:** `[server] auth_token` needs at least 32 characters, and the
  server doesn't start with a shorter one. Replace a shorter token, for
  example with the output of `openssl rand -hex 16`.
- **Breaking:** `[processing] max_blur_work` limits the total work of all
  `blur`, `progressive-blur`, and `sharpen` steps in a request, across all
  its groups, instead of each blur on its own. Each step counts the pixels
  of its image times (sigma² + 10,000), so a single blur may use a slightly
  smaller sigma than before (up to 624 on a 10-megapixel image). A
  progressive blur counts (2 × sigma² + 50,000), so it allows a smaller
  sigma (up to 418 on a 10-megapixel image), and the default limit refuses
  any progressive blur on a 100-megapixel image. A request over the limit
  fails with `422` and the message "blur and sharpen work exceeds the
  limit". Raise the limit if your requests chain large blurs, or set it to
  `"infinity"` to turn it off. See
  [`[processing]`](docs/server-configuration.md#processing).
- **Breaking:** HTTP sources refuse origins in `192.0.0.0/24`,
  `192.88.99.0/24`, and `2001::/23`, which are reserved for protocol use
  (the last includes Teredo tunnel addresses). They were treated as public.
  To reach one, set `address_policy.allow_reserved = true` or list its range
  in `address_policy.allow`.
- HTTP sources allow an IPv4 origin reached through a NAT64 gateway from an
  IPv6-only network, at an address such as `64:ff9b::93.184.216.34`, when
  the IPv4 address is public. Before, every such address was refused. An
  IPv4 range in `address_policy.allow` also matches the NAT64 form of its
  addresses.
- **Breaking:** Request log lines, including the `401` and `404` lines,
  end the path at the source: the first `src`, `src64`, or `enc` segment is
  followed by `REDACTED`, as in `/w=200/src/REDACTED`, and each `wm-src64=`
  value is `REDACTED`. The source follows as `source_url=`, decoded from
  `src64` or decrypted from `enc`, and each watermark source as
  `watermark_source_url=`. Every query value in them, such as an
  `X-Amz-Signature`, and a URL's user name and password, are replaced with
  `REDACTED`. Traces carry the same values. Before, the path was logged as
  sent, with only the values of a fixed list of credential parameters
  redacted, so values such as a `token` or `api_key` were logged.
- **Breaking:** `enc` and `wm-enc=` sources are visible, decrypted, in logs
  and traces. Source encryption hides a source from whoever requests the
  image, not from whoever reads the server's logs. If logs or traces go
  somewhere you don't want your source URLs, drop the `source_url` and
  `watermark_source_url` fields there.
- Every image stored in `[cache]` before the upgrade misses once, and the
  startup sweep deletes those entries. Each original is downloaded once
  more as its images are made again.
- The `[cache]` startup sweep reads the cache's metadata files only after an
  upgrade that changed their format, so restarting a cache with many entries
  takes far less time. The cache records the format it checked in a
  `.metadata-version` file in its root. The first start after this upgrade
  still reads every metadata file.
- A cache root the server can't create or write logs an `error` at startup
  that names the root and the reason, such as `permission denied`, and says
  images are served without being stored. Before, a `warning` said the
  server "could not claim" the root.
- `[cache.output] max_size_bytes` counts each entry's body rounded up to
  whole 4 KiB blocks, plus one block for its metadata file, so many tiny
  entries, such as BlurHash or LQIP responses, can't take far more disk than
  the cap. A cache whose entries now count past its cap evicts down to it
  after the upgrade.
- A full `[cache]` keeps a new image that many requests want sooner, since
  it counts each request that misses the image instead of each write. It
  keeps images made from progressive JPEGs longer, since they cost more to
  render again.
- A `[cache]` uses less memory to track its entries, about 175 bytes per
  stored image instead of over 400, and keeps its counts of the requests
  that miss each image in 4 MB per 50 GB of `max_size_bytes`, allocated at
  startup. Before, a busy 50 GB cache's counts grew to about 70 MB.
- A full `[cache]` deletes a write it won't keep without syncing it to disk,
  which saves most of its write I/O once the popular images don't fit. A
  write that waits more than 5 seconds to be kept or rejected is dropped.
- The hash of each local file and the cache headers of each origin image
  are kept in memory instead of in the `output` cache, so they no longer
  take its space. After a restart, a local file is hashed again, and an
  image from an origin is downloaded again, on its first request. See
  [`[cache]`](docs/server-configuration.md#cache).
- A request for a cached image from a local file no longer opens the file
  while its size and timestamps are unchanged.
- A downloaded original is written to disk in 64 KiB batches, which takes
  less CPU for a large original.
- Concurrent requests for one new original share its download in more
  cases:
  - Requests for an original from an HTTP or S3 source download it once,
    whatever size or format they ask for, while up to 4,096 originals are
    being fetched at once. Before, without `[cache.input]`, requests for
    the same processed image waited for the first download and then
    downloaded it again, and requests for other sizes each downloaded it
    themselves. With `[cache.input]`, requests stopped sharing once 64
    originals were being fetched.
  - Requests for an original from a source with caching turned off
    download it at the same time instead of one after another.
  - When the origin forbids storing the original, waiting requests start
    their own downloads as soon as the origin responds. With
    `[telemetry] log_stages`, their coordination line says
    `bypass (not_stored)` at `info`.
- `[pool] max_queue` defaults to `1024` instead of `64`, so a burst of quick
  requests waits for a turn instead of answering `503`.
- With `meta=strip`, a JPEG, WebP, or AVIF image at 72 dpi no longer carries
  an EXIF block, so it's about 190 bytes smaller. An image at another
  density, set by `dpi` or `[processing] stripped_dpi`, keeps an EXIF block
  with only the density.
- A source whose embedded RGB profile matches sRGB to within 1 level is
  processed as sRGB without converting through the profile, which saves up
  to about 220 ms on a large request. Some pixels can differ from before by
  1 out of 255.
- A WebP original scaled down a lot matches the same image as a JPEG or PNG
  original. Like a JPEG, it's decoded at 1/2, 1/4, or 1/8 of its size, and
  the resize does the rest. Before, a thumbnail under about 200 pixels wide
  differed visibly from the JPEG or PNG one.
- A `detect` or `anchor=smart-face` crop decodes a large image at a reduced
  size when its crop box is small or when no detection will run, such as
  when the detector isn't available for the requested classes or the image
  already has the `fit=cover` target's aspect ratio. When the
  crop falls back to attention cropping, its result can differ slightly.
- `gradient` on an 8-bit image takes less time. A blended color can differ
  from before by one level.
- `autoquality` takes less time on an image with transparency, and with
  `max-bytes` it scores only the quality it delivers.
- With `format=jpeg`, `pad` and `extend` fill with white directly, which
  takes less time to encode. The image is the same unless the result limits
  then scale it down, when pixels next to the padding can differ.
- A `blur`, `progressive-blur`, or `sharpen` result is copied to memory
  before a later resize or a step that rereads pixels, so a request stays
  within the CPU that `max_blur_work` allows.
- A request with `crop=100pct,100pct` and no `crop-ratio`, or with
  `region=0,0,100pct,100pct`, is processed as the same request without them.
  With `debug`, `X-ImagePipe-Ignored-Options` lists the crop or region and
  the options only it made useful, such as `anchor`.
- An HTTP source whose host doesn't resolve logs `unresolved_host` instead
  of `denied_address`. It still answers `404`.
- With `anchor=smart-face` and `[processing] detector_required`, a crop that
  falls back to attention because the face model isn't loaded yet, or isn't
  available, logs a `warning`.
- Cache hits are served faster. The Erlang VM's dirty I/O schedulers, which
  read cached files, again spin briefly before they sleep
  (`+sbwtdio very_short`), so a hit's reads rarely wait for a sleeping
  scheduler to wake. The other schedulers still don't spin.
- `text` log lines are no longer colored when the container runs on a
  terminal, such as with `docker run -t`. Set `[telemetry] log_colors = true`
  to color them by level.
- The server fetches S3 credentials from a provider at startup when an S3
  source allows any bucket. Before, it fetched them at startup only for
  buckets listed under `buckets`.
- The server keeps the bytes of up to 64 recently used watermark images in
  memory, so a watermark from an origin is no longer downloaded for every
  processed image.

### Removed

- **Breaking:** `[cache.input]`, the cache for originals, and the file
  source's `copy` setting. The server now refuses to start with either, so
  remove them from `config.toml`. It doesn't delete an existing
  `[cache.input]` directory, so delete it yourself.
- **Breaking:** `[http] allow_debug_headers`. A request's `debug` option
  always adds the debug headers. Remove the setting from `config.toml`. With
  signed URLs, only your app can add `debug`.
- **Breaking:** `[processing] request_watermarks`. Requests may always name
  their own watermark with `wm-src64` or `wm-enc`, and its image still has to
  come from a configured source, like the main image. Remove the setting from
  `config.toml`.

### Fixed

- A server that can't listen on `[server] port` or `health_port`, such as a
  port another process uses, prints a line naming the setting and exits
  with status 1. Before, it printed a crash report and a line for each
  application it stopped.
- The server refuses to start when `[server] mount_path` has a character
  other than letters, digits, and `-._~` between its slashes, such as a
  space or `é`. Before, it started and answered every image request with
  `404`.
- A malformed request is no longer logged. Its `400` line quoted the raw
  request, so a request with a bad `Authorization` header put the token in
  the log.
- `/health/ready` answers `503` while the server's image processing
  restarts after a crash. Before, it answered `200` while every image
  request failed.
- The lines the libraries the server uses log while it starts, such as the
  CA certificates loading, follow `[telemetry] log_level` and `log_format`.
  Before, they were always text and ignored `log_level`.
- The log keeps every line the server can write. Before, it kept at most
  500 lines a second and dropped the rest without a notice.
- A log collector that reads the container's output slowly no longer delays
  requests. Before, a request could wait several seconds. Up to 10,000 lines
  can wait to be written. Lines past that are dropped, and a `notice` line
  says when dropping starts and stops. See
  [Logging](docs/server-deployment.md#logging).
- A request that chains many operations, such as a watermark in each of a
  dozen groups, no longer crashes the server. libvips ran out of stack
  rendering the chain. The image is now copied to memory once six
  operations have run since its last copy, and libvips gets 8 MB of stack,
  up from 320 KB.
- A request line's path includes `[server] mount_path`, as sent. Before, the
  mount path was left out, so a URL from a CDN's log didn't match the
  server's.
- With `log_requests`, every `4xx` request line logs at `warning`. Before, a
  `413`, `415`, or `422`, and a `400` for an invalid source, logged at
  `error`. The request line for an invalid source or output gives
  `reason="invalid source"` or `reason="invalid output"`.
- The request line for a `403` invalid signature, a `400` signed URL sent to
  a server without `[url] keys`, a `410` expired URL, and a `404` concealed
  source that doesn't decrypt carries `reason=`.
- A cached image whose delivery failed after its headers were sent logs its
  request line at `error`, with status `200`. Before, the line had no
  status and logged at `warning`.
- A request path with bytes that aren't valid UTF-8 is logged and traced
  with `U+FFFD` in their place.
- The request line of a `HEAD` request that misses the cache no longer
  shows a body size.
- A request whose `src` URL holds a user name or password that isn't valid
  UTF-8 once decoded keeps its request line.
- A preset or request default in `[processing]` with a `wm-enc` token that
  `[url] source_encryption_keys` can't decrypt stops the server at startup.
  Before, the server started and every request using the token answered
  `404`. A preset with `wm-enc=unset` no longer needs
  `source_encryption_keys`.
- When a later preset or URL option unsets or replaces a value from a
  preset or the request defaults, the value that one replaced still
  applies. With a
  request default of `format-q=avif:50` and a preset `q80` defined as
  `q=80`, `/preset=q80/q=unset` encodes AVIF at 50. A preset that names
  other presets gives the same result as listing them in the URL.
- The request defaults apply to a URL's or preset's first group even when
  that group holds only `unset` options. Before, they moved to the next
  group, so `w=unset/-/blur=2` with a default `w=200` was still resized to
  200 pixels wide. A preset with such a group, in any position, can't take
  other options in the URL. Adding one answers `400`.
- A URL's `anchor-offset`, `extend-at`, or `extend-offset` no longer
  replaces the crop target or canvas from a preset or the request defaults.
  Before, `anchor-offset=5,5` dropped a preset's `anchor`.
- A request with `format=webp` and lossless WebP (`webp-options=lossless` or
  `[processing] webp_options.lossless`) no longer fails with `400` when it,
  a preset, or the request defaults set `autoquality` or `max-bytes`.
- A request that stopped waiting for another request's download of an
  original, just as that download finished, no longer keeps the original
  locked for later requests.
- An image decoded while its original downloads no longer waits behind
  newer requests for its encode. Before, it could fail with `503` after its
  decode had finished.
- With a `[pool]`, a request that waits for its turn while its original is
  still downloading answers `503` once it has waited `queue_timeout`, and
  answers a processing error, such as a `415`, without waiting for a second
  turn. It no longer fails with `503` 60 seconds after its original
  finished downloading when `queue_timeout` plus `processing_timeout`
  allows longer.
- An HTTP source fetch that runs out of `fetch_timeout` while waiting for a
  pooled connection logs `receive_timeout` instead of `pool_timeout`. When
  the host resolves to several addresses, a fetch no longer tries the next
  one with less than 100 ms of `fetch_timeout` left.
- When none of an HTTP source's addresses accepts a connection or answers
  in time, the source keeps its cached DNS answer while it looks the host up
  again. Before, other requests to that origin waited for a new lookup.
- An S3 credential fetch from a provider that hangs fails after 30 seconds,
  and the next request fetches again. Before, a hung fetch held up every
  request for those credentials until the server restarted.
- S3 credentials that a provider returns with less than five minutes left
  are fetched again at half their remaining time, instead of every five
  seconds.
- S3 credentials whose access key, secret, or session token holds a line
  break or NUL are rejected: static ones at startup, and ones from a
  provider when they're fetched, which answers `500` and logs which field
  was invalid. Before, every fetch with them failed with `502`.
- When loading the face or object model fails at startup, image processing
  keeps running, and the server logs a warning and retries the load.
- When the first load of the face or object model fails, requests waiting
  for it fail with that error at once instead of each trying the load again.
- The daily sweep of the cache's leftover files keeps running after one of
  the cache's processes restarts, and after a sweep fails.
- A `debug` response from a server without a `[cache]` leaves out
  `X-ImagePipe-Cache-Key`.
- An image scaled down to fit `max_result_width`, `max_result_height`,
  `max_result_pixels`, or a format's size limit keeps the exact colors of
  its semi-transparent pixels and uses the request's `kernel`. Before, a
  `kernel=nearest` result was smoothed.
- Downscaling a 16-bit image or watermark without transparency no longer
  darkens it slightly, and a 16-bit original delivered at 8 bits rounds each
  value to the nearest level.
- An `enlarge` or a `kernel=nearest` resize of an image with an EXIF
  orientation, `rotate`, or `flip` gives the same pixels as rotating or
  flipping first and then resizing.
- A `crop` placed by an anchor or focus point, followed by a resize, lands
  where it would on a full-size decode. A thin `crop` or `region` of a JPEG
  or WebP image blends in far fewer pixels from just outside it.
- Resizing a JPEG or WebP image only a few pixels high or wide, such as a
  2000×3 image at `w=100`, no longer fails with `415`. Neither does
  shrinking a WebP so far that its short side would be under one pixel,
  such as `w=1/dpr=0.5`.
- A watermark with an opacity below `1` blends at its exact faded alpha.
- `png-options=palette` gives a palette PNG from a 16-bit result, such as
  one with `hdr=preserve`. `png-options=bitdepth:1` on a grayscale result
  turns values below 128 black and the rest white, and `bitdepth:1`, `2`, or
  `4` on a 16-bit result encodes at 8 bits. `png-options=palette,bitdepth:16`
  multiplies 8-bit color by 257, as `bitdepth:16` without `palette` does.
- With `meta=keep` and a `profile` that converts the colors, the kept EXIF
  no longer carries the original's white point and primaries, and its
  `ColorSpace` tag matches the result. An image delivered in sRGB without a
  color profile has `ColorSpace` sRGB when the original has the tag.
  Before, the tag said Uncalibrated.
- An image whose EXIF dates aren't plain numbers no longer fails with `500`
  when metadata is stripped.
- A `crop-ratio` far from the `crop` size's own ratio, such as `1:4000` for
  a square crop, no longer fails with `500`. A `trim` tolerance with
  hundreds of digits no longer fails with `500`, and tolerances above
  `2147483647` fail with `400`.
- `output=info` reports an exact `dpr` for a tall, narrow image that the
  result limits scale down.

### Security

- **Breaking:** An S3 `container_credentials` provider's `base_url` must use
  `https`, a loopback host, or the ECS or EKS credential endpoint, as
  `full_uri` already must. The server doesn't start with a plain-`http`
  `base_url` on another host. Before, the credential token could be sent to
  any `base_url`. The default `base_url` is unaffected.
- `/health/live` and `/health/ready` responses send
  `X-Content-Type-Options: nosniff`.
- Plain-text error responses, such as the `400` and the `405`, send
  `X-Content-Type-Options: nosniff`. A `400` body quotes the request path,
  so a browser that sniffs content types could otherwise render it as HTML.
- When an HTTP source follows a redirect to another host, port, or scheme,
  the request no longer carries the source's `request_headers` or
  `bearer_token`. A redirect from `https` to `http`, or to a URL with a user
  name or password, fails with `502`.
- A crash report no longer prints the configured origin credentials, such
  as S3 keys and authorization headers.
- Redacting a request path for the logs, and echoing it in a `400`
  response, take time in proportion to the path's length. Before, an
  unsigned request with many `wm-src64=` segments could take seconds of CPU.
- The log and traces cap how much of each error reason and value they
  print, so a large value can't produce an unbounded log line or span.
- The Docker image no longer trusts the `emSign ECC Root CA - G3`,
  `emSign Root CA - C1`, and `emSign ECC Root CA - C3` root certificates,
  which Mozilla removed after eMudhra issued intermediate certificates
  whose private keys are known. With them, anyone who could intercept the
  server's traffic to an origin could pose as that origin. Debian's
  `ca-certificates` package still includes some of them, so the image
  removes them itself. Servers running an earlier image still trust them.
  The fallback list the OpenTelemetry exporter uses when the system has no
  CA certificates no longer includes them either.
- Updated `plug_crypto` to 2.2.1, which fixes
  [CVE-2026-105963](https://osv.dev/EEF-CVE-2026-105963): its key
  derivation could write a secret key to the logs when given bad
  arguments. The server uses `plug_crypto` only to compare tokens, so it
  wasn't affected, but vulnerability scanners flag 2.2.0.

## [0.3.0] - 2026-10-18

### Added

- The `kernel` URL option sets the filter a group's resize uses: `nearest`,
  `linear`, `cubic`, `mitchell`, `lanczos2`, `lanczos3` (the default),
  `mks2013`, or `mks2021`. With `kernel=nearest` in the first group, a large
  JPEG or WebP source is decoded at full size, so the request takes longer
  and uses more memory. See [kernel](https://github.com/hlindset/image_pipe/blob/v0.3.0/image_pipe/docs/processing/resize.md#kernel).
- A [`priority=low`](https://github.com/hlindset/image_pipe/blob/v0.3.0/image_pipe/docs/processing/request.md#priority) request waits for
  spare capacity in the processing pool: it starts only when no normal
  request is waiting, and a normal request that finds the queue full takes
  its place. `[pool] low_priority_max_concurrency` limits how many run at
  once. It defaults to half of `max_concurrency`, rounded down, and at
  least 1. A low-priority request waits for the original to finish downloading
  before processing starts. Its processing spans in traces carry `priority`,
  and one that a full pool turned away logs at `info` instead of `error`.
- The `503` for a full processing queue or a queue timeout has a
  `Retry-After` header. Its value is `[pool] queue_timeout` converted to
  whole seconds, rounded up.
- `[processing] max_blur_work` limits `blur` and `progressive-blur`: the
  pixels of the image being blurred, times the square of the sigma, can't
  exceed it. A blur over the limit fails with `422`.
- `dns_cache = false` in a `[sources.<name>]` table turns off the HTTP
  source's DNS cache, for a server whose DNS resolver already caches and
  whose TTLs should apply exactly.
- `[telemetry] log_stages = true` also logs a line for each stage of each
  request, such as each cache lookup, the decode, and the encode. It needs
  `log_requests` on.
- `[telemetry] log_format` writes each log line as one JSON object:
  `"json"`, or `"gcp"`, `"datadog"`, or `"elastic"` for those log collectors'
  field names. The default is `"text"`. A request's fields are under an
  `image_pipe` key.
- The request span carries the method and path as `http.request.method`,
  `url.path`, and `url.query`.
- The server logs a warning, once per directory, when the `image_pipe`
  directory in `TMPDIR` can't be used to stage originals, so they are held
  in memory instead. The request's log line then has `staging=memory` and
  `staging_reason`.
- A file system cache logs at `info` when it claims its cache root, naming
  the host. A server that refused its cache root, because another server
  used it, logs at `info` when it takes the root over and requests use the
  cache again.
- An S3 source logs a warning when a fetch of its provider's credentials
  fails, naming the bucket and the provider module, and logs at `info` when a
  fetch succeeds again.

### Changed

- **Breaking:** `[telemetry] log_requests` defaults to `true`, and logs one
  line per image request instead of one per stage: the method, path,
  status, duration, and bytes sent, then the cache outcome, source, sizes,
  operations, and stage timings. A `5xx`, or a response that failed partway
  through sending, logs at `error`, and a `4xx`, a result that didn't come
  out as requested, or a failed cache read at `warning`. Failed and dropped
  cache writes log their own `warning` lines, `image_pipe cache write` and
  `image_pipe cache stage`, with the error category. The path is as sent,
  with a presigned source URL's credentials, such as an `X-Amz-Signature`
  value, redacted. Set `log_stages = true` to also get the stage lines that
  `log_requests = true` gave before, or `log_requests = false` for no
  request lines.
- **Breaking:** The server no longer accepts HTTP/2 over plain HTTP (h2c,
  HTTP/2 with prior knowledge). Configure the load balancer or proxy in front
  of the server to connect with HTTP/1.1. Before, an HTTP/2 request that
  took longer than `[server] read_timeout` lost its response, along with
  every other request on its connection.
- **Breaking:** The server fails at startup when a preset in
  `[processing.presets]` or `[processing] request_defaults` sets options
  that can't be combined, such as `anchor=top/detect=face` or
  `q=80/autoquality=50`, names a `wm` that isn't in
  `[processing.watermarks]`, or uses `wm-src64` or `wm-enc` without
  `request_watermarks = true`. Requests using them failed with `400` unless
  the URL replaced the conflicting options. Remove one of the conflicting options, or the watermark option.
- **Breaking:** A `blur` or `progressive-blur` over the default
  `max_blur_work`, 4,000,000,000,000, fails with `422`. `blur=1000` on a
  10-megapixel photo took about 7 seconds and now fails. Raise
  `[processing] max_blur_work` to allow larger blurs.
- AVIF's default quality is 56, down from 63. Files are about 18% smaller.
  The median image scores 78 instead of 82 on
  [SSIMULACRA2](https://github.com/hlindset/image_pipe/blob/v0.3.0/image_pipe/docs/choosing-an-autoquality-target.md#choosing-a-target),
  close to the JPEG default's 77. To keep 63, set
  `format_quality = { avif = 63 }` under `[processing]`.
- A response's cache key and `ETag` no longer depend on the quality and
  encoder settings of other formats. Changing the AVIF quality or
  `avif_options` under `[processing]` leaves them unchanged for WebP responses and
  for requests with a `format`, such as `format=jpeg`. A response without
  `format`, for a client that accepts neither AVIF nor WebP, still depends
  on every format's settings. After upgrading, cached image responses miss
  once and clients download each image again once.
- A request with `pad=0` gets the cache key and `ETag` of the same request
  without `pad`, and a `gradient` or `progressive-blur` that starts or stops
  at `-0.0` gets those of one at `0`. Cached copies of such requests miss
  once after an upgrade.
- Cached `output=blurhash`, `output=lqip-css`, and `output=info` responses
  that include a placeholder miss once after upgrading, since placeholders of
  transparent images changed.
- A server without `[cache]` keeps the content hashes of up to 10,000 local
  files in memory, so a request for an unchanged file checks its size and
  timestamps instead of reading and hashing it. For a 5.5 MB PNG this saves
  about 3 ms per request. For a remote original, a request with
  `If-None-Match` gets `304` without contacting the origin while the
  origin's cache lifetime lasts. Cache lookup stage lines and spans report
  these lookups in the `memory` pool.
- An HTTP source keeps the addresses a hostname resolves to for 10 seconds,
  so a busy origin is no longer looked up before every fetch. The addresses
  are still checked against `address_policy` on every fetch. When none of
  the addresses accepts a connection or answers in time, the source looks
  the hostname up again and tries once more if the answer changed.
- `blur` and `sharpen` buffer the image in memory before filtering it.
  `sharpen=10/w=8000/h=8000/enlarge` took 14 s and now takes under 1 s. A
  request with `blur` or `sharpen` holds one copy of the image in memory at
  that point.
- A watermark on an image with a color profile is about 5 ms faster when the
  output is sRGB, which is the case with the default `profile=strip` and with
  `profile=srgb`. Partly transparent watermark pixels over colors outside
  sRGB, such as on a Display P3 photo, blend slightly differently.
- A `format-q` entry for `png` applies only when PNG has a palette, like `q`.
  Before, a URL with one and no palette failed with `400`, even when the
  response wasn't PNG, and one in `request_defaults` or a preset made every
  request fail.
- A `detect`, `anchor=smart`, or `anchor=smart-face` crop whose box covers
  the whole image, such as `crop=8000,8000/detect=face` on a smaller image,
  runs no detection. Before, with a failing detector the response wasn't
  stored, or failed with `500` under `detector_required = true`.
- A server error (`5xx`), such as a `502` for a failing origin, gets
  `Cache-Control: no-store` in place of `max-age=0, private,
  must-revalidate`, so a CDN doesn't keep it.
- Log lines start with the date and time, as in
  `2026-10-14 19:55:23.967 request_id=abc [info] ...`.
- Uses `image_pipe`
  [0.3.0](https://github.com/hlindset/image_pipe/blob/v0.3.0/image_pipe/CHANGELOG.md).

### Fixed

- `autoquality` scored images with transparency as if they were shown on
  black, so changes at their edges and in their transparency didn't count,
  and transparent margins raised the score. A logo could get AVIF quality 22
  where it needed 31. It now scores the visible area against both a dark and
  a light background, and keeps the lower score. Images with transparency
  can get a higher quality and larger files.
- `autoquality` together with `max-bytes` could ship a lower quality than
  `max-bytes` alone. The byte budget now gets its own encodes.
- Content-aware crops with `detect` or `anchor=smart-face` for a small
  output detected on the resized image. `w=64/h=64/fit=cover` on a
  6000×4000 source gave the detector 96×64 pixels, so small faces and
  objects were missed. Detection now gets at least 640 pixels on the long
  edge, or the whole source when it's smaller, and such requests decode at
  that size.
- The detector warmup gave up after three failed attempts, about a third of
  a second, so with `detector_required = true` detection requests answered
  `503` until a restart. It now retries, at most a minute apart, until the
  models load, and logs at `info` when they do.
- Detection requests that arrived before the face or object model had
  loaded, such as during startup warmup, each downloaded and loaded the
  model. They now wait for one load.
- With `detector_required = true`, an `anchor=smart-face` crop called the
  detector before its models were ready, so it could download a model during
  the request. Until the face model is ready, such a crop uses attention
  cropping without calling the detector, and the response isn't stored
  while the face model can still become ready.
- The `image_pipe.transform.detect.model` trace span and its log line report
  an unavailable model as `unavailable` instead of `error`.
- A `crop` or `region` followed by a resize could give a different size for
  a JPEG source than for the same image as PNG. `crop=101,1500/w=50` gave
  50×750 instead of 50×743. The size is now the same for every source
  format, in the image and in `output=info`.
- A `region` whose width or height came to less than half a pixel, such as
  `region=0,0,0.3,1`, failed with `500`. It now keeps one pixel.
- A `region` that started inside the last pixel column or row, such as
  `region=99.99pct,0,10,10`, failed with `400`. It now starts at the last
  pixel.
- A large `pixelate` block size, such as `pixelate=2000` on a 4000×2667
  JPEG, failed with `415`. It now works.
- An `extend-offset` that landed exactly on a half pixel, such as
  `extend-offset=0,1.25` with `dpr=2`, placed the image 1 pixel off. It now
  rounds ties to even, as crops, watermarks, and padding do.
- Watermarks, `bg`, `colorize` over transparent areas, JPEG output of an
  image with transparency, and resizing or rotating an image with
  transparency could make a color one level darker than the exact result.
  These now round to the nearest level.
- `format=png` with `q`, from the URL, `request_defaults`, or a preset,
  failed with `400` when PNG had no palette. PNG without a palette now
  ignores `q`.
- `png-options` with `bitdepth:2` or `bitdepth:4` wrote wrong gray levels,
  and a `bitdepth` of `1`, `2`, or `4` on a result with alpha or color
  failed with `500`. Grayscale results without alpha now keep their gray
  levels, and other results without a palette encode at 8 bits.
- `png-options=bitdepth:16` scaled 8-bit color by 256 instead of 257, so
  only white reached 65535.
- `output=blurhash` and `output=lqip-css` rendered transparency on black.
  They now render it on white, unless `bg` sets a background, matching the
  JPEG the same URL returns.
- `output=info` reported `dpr` from before the scale-down to the result
  limits, so dividing its width by `dpr` gave less than the CSS width.
- `output=info` reported a `result` size for a URL whose image request fails
  with `422` because it exceeds `max_intermediate_pixels`. It now fails with
  `422` too.
- `output=info` with `format=webp`, on a server whose result limits are
  above 16,383 pixels, shared its cache entry and `ETag` with other formats.
- An SVG source with `fit=stretch` and one axis, such as `w=480/fit=stretch`,
  or with only `min-w` or `min-h`, stayed at its own size instead of
  rendering at the requested size.
- An SVG source ignored `page`, so `page=1` answered `200` with the only
  image. A `page` past `0` now fails with `422`.
- A request that reached `[pool] processing_timeout` while its source was
  still downloading failed with `500` or got no response. It now fails with
  `503`.
- A request for another variant of a source that was still downloading, such
  as `w=50` while `w=100` was fetching the same image, could fail with `504`.
  It now waits only for the download.
- A request to an `http` or `s3` source that waited past `pool_timeout` for
  a free connection got no response, and the connection stayed open. Such
  requests now fail with `504`.
- An `http` source could run past `fetch_timeout` while looking up the host
  name, or by waiting for a response at each of a name's addresses in turn.
  Fetches now fail with `504` at `fetch_timeout`, except that a connection
  attempt can run past it by up to `connect_timeout`.
- An `http` source URL whose query has a space or a non-ASCII character,
  such as `?a b`, is fetched with those characters percent-encoded. Before,
  the request failed with `502`.
- Conditional headers in an `http` source's `request_headers`, such as
  `if-none-match`, made the request fail when the origin answered a first
  fetch with `304`. Sources now drop `if-none-match`, `if-modified-since`,
  `if-match`, `if-unmodified-since`, and `if-range`.
- A watermark whose stored copy in the input cache was corrupt made every
  request using it fail with `415` until the copy was evicted. The copy is now
  discarded, and the next request fetches the watermark again.
- A file system cache could hold more than `max_size_bytes` on disk and not
  bring it back down, after a read or write during its startup scan, a
  crashed startup scan, or an upgrade that changed its metadata format.
- A file system cache that restarted while a write was stuck on disk for
  more than 25 seconds, as on a hung network mount, kept counting that
  write's bytes, so until the next restart it dropped more writes and
  evicted more entries than it needed to.
- A file system cache that was full and busy with other writes could keep an
  original's outdated expiry time or content identity, so requests checked
  with the origin, or downloaded the changed original, every time.
- A source's `bearer_token`, or a `container_credentials` provider's
  `auth_token`, with a line break or NUL passed the startup check, and every
  fetch from that source then failed. The server now refuses to start,
  naming the setting.
- Log lines are no longer preceded by a blank line, which log collectors
  stored as an empty entry.
- The server closed new connections well below `[server] max_connections`.
  The cap was split over up to 100 connection acceptors, and a connection
  that reached a full acceptor waited about five seconds, then was closed,
  even while the server had room. `max_connections` is now an exact cap.
- The configuration reference now gives the defaults of `format_order`,
  `webp_options.effort`, `avif_options.effort`,
  `avif_options.subsample_mode`, `svg.max_render_pixels`, and the
  `address_policy.allow_*` settings, which it left blank.

### Security

- Bandit 1.13.1 fixes two advisories:
  - An HTTP/2 client that trickled window updates could keep a stream's
    send blocked indefinitely (GHSA-69m6-wcv4-rwcf). Earlier releases were
    exposed through HTTP/2 over plain HTTP, which this release also turns
    off.
  - An HTTP/1 request target's authority wasn't validated, so a client could
    choose `conn.host` and `conn.port` (GHSA-v53v-9hvg-37jf). The server
    doesn't read either.

## [0.2.0] - 2026-10-13

### Added

- The `IPS_CONFIG_TOML` environment variable holds the whole TOML
  configuration, for platforms that can't mount a configuration file. `IPS_`
  setting variables override it as they override the file. Setting both
  `IPS_CONFIG` and `IPS_CONFIG_TOML` is an error.
- SVG originals and SVG watermarks render like other images. An SVG renders
  straight at the size the request needs, so it stays sharp at any size, and
  a resize can make it larger than its own size without `enlarge`. Without a
  `format` or a negotiated one, the result is a PNG.
- `[processing.svg]` configures SVG rendering: `font_dirs` and
  `fallback_family` for the fonts SVG text renders in (mount a font
  directory into the container, since no system fonts are used), and
  `max_bytes`, `max_render_work`, and `max_render_pixels` to limit the work
  an SVG can cause. A `font_dirs` entry that doesn't exist, or a file in it
  that isn't a font, stops the server from starting.
- Logs and traces have an `image_pipe.source.svg_render` span for each SVG
  rendered, with its own and rendered sizes, the estimated work, and the
  limit that rejected an SVG.
- Caches delete files they can't read, such as ones another ImagePipe
  version wrote, once the files are more than an hour old. The
  `image_pipe.cache.sweep` span reports them as `unreadable`.
- Cache lookup and write spans, and cache stage span events, carry a
  `cache_key` attribute, the hash of the entry's cache key. Lookup spans also
  carry `entry` (`response` or `source_record`), and stage events carry
  `pool` (`output` or `input`).
- Cache write log lines and spans carry `bytes`, the size of the stored
  image, and lookups carry it on a hit for a processed image. Write spans
  also carry `estimated_cost_us`, the work the cache estimates it took to
  make the image.
- The `image_pipe.request` span carries a `request_id` attribute, the ID
  that tags the request's log lines.
- Traces have an `image_pipe.source.decode_open` span for each time the
  original is opened for decoding.

### Changed

- **Breaking:** `[cache.output]` and `[cache.input]` need `max_size_bytes`.
  A cache without it stops the server from starting with
  `cache.output.max_size_bytes: required`. Set `max_size_bytes` on each
  cache, below the free space on its volume.
- **Breaking:** Each cache `root` serves one server. The server writes a
  `.image-pipe-owner` file into each cache root. While another server keeps
  that file updated, the server logs an error and runs without that cache,
  and it takes the root over once the other server stops. Give each replica
  its own cache volume. A server takes over a root left by a crashed server
  on another host about 30 seconds after it starts.
- **Breaking:** A source's `internal_cache` takes `"enabled"` or
  `"disabled"`, and defaults to `"enabled"`. Replace
  `internal_cache = "auto"`, which meant the same as `"enabled"`.
- **Breaking:** An `allowed_hosts` entry of an `http` source allows only the
  scheme's default port, 80 or 443, including for redirect targets. Add an
  entry with the port, such as `"assets.example.com:8443"`, for an origin on
  another port. A `base_url` with a non-default port needs that port in
  `allowed_hosts` when the list is set. A malformed entry, such as
  `"assets.example.com:https"`, stops the server from starting.
- **Breaking:** The `image_pipe.cache.eviction` trace event and the cache
  eviction log line report `trigger` as `admission` or `startup` instead of `reconcile`.
- Processed images and originals cached by an earlier version miss once,
  because cache keys and file names changed. The cache refills as requests
  come in and deletes the old files. Cache keys now also include the SVG
  renderer and the fonts, so changing the fonts or the fallback family makes
  cached images miss again.
- The cache keeps the images that are requested often and took the most
  work to make for their size. At startup it reads only file names, so a
  large cache is ready sooner.
- Responses no longer wait for the cache volume. A processed image is stored
  in the background after it's sent, and a downloaded original while the
  request processes it. A request waiting for another request's image or
  original stops waiting when it isn't stored 2 seconds after it was sent or
  downloaded, and the `image_pipe.cache.coordination` trace event reports
  `reason` as `deadline`.
- When the cache volume can't keep up, writes are dropped instead of queued,
  and unfinished writes count against `max_size_bytes`. A write evicts what
  it needs before it's stored, so stored images stay under
  `max_size_bytes`. An image larger than a twentieth of `max_size_bytes`, or
  256 MiB, is never stored. Each dropped write logs `stage_dropped` at
  `warning`.
- A response to a URL with `expires` drops `stale-while-revalidate` and
  `stale-if-error`, because caches can't use them alongside its
  `must-revalidate`.
- Each trace span is exported when it ends, not when the request finishes.
- With `trust_traceparent`, a request that carries a `traceparent` header
  follows the caller's sampled flag. Before, it was always exported.
- The server uses about 140 MiB less memory: it loads its code when it first
  needs it instead of all at startup. Set `RELEASE_MODE=embedded` to load
  everything at startup.
- Before it reports ready, the server processes a small image in each output
  format, so the first requests don't wait for the image-processing code to
  load or an encoder to start. `/health/ready` now answers `503` until then, including on the
  separate `health_port` listener.
- Images process faster, PNG most of all. The Docker images now ship zlib-ng
  2.3.3, libjpeg-turbo 3.2.0 and libpng 1.6.59 in place of Debian's zlib,
  libjpeg-turbo and libpng. Across a set of typical requests, latency dropped
  by about a quarter, and by more than half for some PNG resizes.
- The server handles about 5–10% more images per second when the container
  has a CPU limit: the Erlang VM's schedulers no longer spin while they wait
  for work, which took CPU that image processing needed.
- `trim` is faster on images under a megapixel.
- PNG originals, and others that need no shrink-on-load, are opened once
  instead of twice.
- Uses `image_pipe`
  [0.2.0](https://github.com/hlindset/image_pipe/blob/v0.2.0/image_pipe/CHANGELOG.md).

### Removed

- **Breaking:** `node_id`, `state_dir`, `flush_interval`,
  `cleanup_interval`, and `state_ttl` in `[cache.output]` and
  `[cache.input]`. The cache keeps request counts in memory, so after a
  restart it keeps its entries and learns again which are requested most.
  Remove the settings, and delete each cache's `state_dir`, by default
  `.cache_state` under its root.
- **Breaking:** `eviction_victim_limit` and `reconcile_interval` in
  `[cache.output]` and `[cache.input]`. Remove them from your configuration.
- **Breaking:** `window_ratio`, `sketch_depth`, `sketch_width`,
  `aging_sample_size`, `doorkeeper_cardinality`, `doorkeeper_fpr`, and
  `path_prefix` in `[cache.output]` and `[cache.input]`. Remove them from
  your configuration. The cache no longer reads or cleans up the entries
  under a `path_prefix` directory, so delete that directory.
- **Breaking:** `rescan_interval` in `[cache.output]` and `[cache.input]`,
  and the `image_pipe.cache.rescan` span and log line. Remove
  `rescan_interval` from your configuration. A cache deletes leftover files
  after its startup scan and then every 24 hours.
- **Breaking:** The `image_pipe.cache.warm_start` span and the cache flush
  and cleanup span events. Remove alerts or queries that use them.
- Cache stage events no longer report `stage_cleanup_error`.

### Fixed

- A cache write log line and span report an error when the cache isn't
  running, instead of reporting the image as written.
- A comma inside a quoted `Accept` parameter, as in
  `image/webp;x="a,b";q=0`, no longer splits the entry and drops the `q=0`,
  so the server no longer chooses a format the client excluded.
- With `[http] allow_origin` set, cross-origin scripts can send conditional
  requests such as `If-None-Match` and read headers such as `ETag` and
  `Content-Disposition`. Preflight requests get
  `Access-Control-Allow-Headers: *`, and responses get
  `Access-Control-Expose-Headers: *`.
- With `max-bytes`, a quality search that ran out of encode attempts ships
  the highest encoded quality that fits instead of the lowest. When only the
  lowest quality fits, `X-ImagePipe-AQ-Outcome` and the logs report `hit`.
- A `crop` placed with `focus` on an image with an EXIF orientation other
  than 1 or 5 could land one pixel off when its position fell on a half
  pixel.
- The source cache stores and reuses originals whose `Cache-Control` has a
  qualified `private="..."` or `no-cache="..."` naming only headers
  ImagePipe doesn't keep, such as `private="Set-Cookie"`. Before, they were
  never stored, or revalidated on every request.
- Concurrent fetches from an `http` source just after startup could fail.
  They now wait for the connection pool to start.
- A CMYK or other non-RGB source with an embedded color profile and more
  pixels than `max_intermediate_pixels` fails with `422`, like other
  oversized images, instead of `415`.

## [0.1.0] - 2026-10-09

### Added

First release of the standalone ImagePipe server.

- Run a dedicated HTTP image service from the published Docker images at
  `ghcr.io/hlindset/image_pipe_server`, or build it as a Mix release. Configure
  it through TOML and environment variables, without writing an Elixir
  application.
- Configure file, HTTP(S), and S3 sources, filesystem caches, signing keys,
  presets, and processing limits. Load secrets from mounted files.
- Serve images under a configurable mount path, with health checks, request
  IDs, optional bearer authentication, logging, and OpenTelemetry export.
- Choose a base image or a vision image with bundled face and object detection
  models.

[Unreleased]: https://github.com/hlindset/image_pipe/compare/image_pipe_server-v0.8.0...HEAD
[0.8.0]: https://github.com/hlindset/image_pipe/compare/image_pipe_server-v0.7.0...image_pipe_server-v0.8.0
[0.7.0]: https://github.com/hlindset/image_pipe/compare/image_pipe_server-v0.6.0...image_pipe_server-v0.7.0
[0.6.0]: https://github.com/hlindset/image_pipe/compare/image_pipe_server-v0.5.0...image_pipe_server-v0.6.0
[0.5.0]: https://github.com/hlindset/image_pipe/compare/image_pipe_server-v0.4.0...image_pipe_server-v0.5.0
[0.4.0]: https://github.com/hlindset/image_pipe/compare/image_pipe_server-v0.3.0...image_pipe_server-v0.4.0
[0.3.0]: https://github.com/hlindset/image_pipe/compare/image_pipe_server-v0.2.0...image_pipe_server-v0.3.0
[0.2.0]: https://github.com/hlindset/image_pipe/compare/image_pipe_server-v0.1.0...image_pipe_server-v0.2.0
[0.1.0]: https://github.com/hlindset/image_pipe/releases/tag/image_pipe_server-v0.1.0
