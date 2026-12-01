defmodule ImagePipe do
  @moduledoc """
  Processes images in your own code, and holds the configuration that
  `ImagePipe.Plug` serves images with.

      builder =
        ImagePipe.URL.new()
        |> ImagePipe.URL.group(resize: [width: 400, height: 300, fit: :cover])
        |> ImagePipe.URL.output(format: :webp)

      {:ok, result} = ImagePipe.run(ImagePipe.config(), builder, {:file, "cat.jpg"})

  `config/1` builds a configuration, `ImagePipe.URL` describes what to do to
  the image, and `run/4` returns the result. `write/5` writes it to a file
  instead. [Processing images in Elixir](processing-in-elixir.md) walks
  through it.

  An instance is a supervised process that holds a configuration and starts
  the processes its caches need. Run one with `child_spec/1` when a mount's
  configuration reads runtime values, such as environment variables, or when
  the configuration uses a cache. `ImagePipe.Plug` mounts, `run/4`,
  `write/5`, `validate/2`, and `url_config/1` find it by name.
  """

  use Boundary,
    deps: [
      ImagePipe.API,
      ImagePipe.Cache,
      ImagePipe.Config,
      ImagePipe.Debug,
      ImagePipe.Decode,
      ImagePipe.Delivery,
      ImagePipe.Execution,
      ImagePipe.Format,
      ImagePipe.Output,
      ImagePipe.Plan,
      ImagePipe.Presets,
      ImagePipe.Processing,
      ImagePipe.ProcessingPool,
      ImagePipe.Representation,
      ImagePipe.Response,
      ImagePipe.Security,
      ImagePipe.Settings,
      ImagePipe.Source,
      ImagePipe.Telemetry,
      ImagePipe.Transform,
      ImagePipe.URL
    ],
    exports: [Plug, Result]

  alias ImagePipe.Config
  alias ImagePipe.Delivery.Budget

  @doc """
  Builds the configuration that `ImagePipe.Plug` mounts, instances, and
  `run/4` use.

      config =
        ImagePipe.config(
          sources: [
            media: [
              adapter: ImagePipe.Source.File,
              match: :path,
              options: [root: "/srv/images", root_id: "media"]
            ]
          ],
          presets: %{"card" => "w=400/h=300/fit=cover"},
          quality: 82
        )

  Invalid options raise `ArgumentError`, without credentials in the message.
  Building a configuration reads no sources or caches. Inspecting one hides its
  values.

  [Elixir configuration](configuration.md) shows which settings belong here and
  which belong to a mount, a source, or a request.

  `keys` and `source_encryption_keys` set which URLs an `ImagePipe.Plug`
  mount accepts. Without `keys`, a mount raises `ArgumentError` on every
  request unless `allow_unsigned` is `true`. `base_url`, `encrypt_source`,
  and `iv_mode` only affect URLs built from the configuration with
  `url_config/1`.

  ## Options

  #{ImagePipe.Config.options_docs()}
  """
  @spec config(keyword()) :: Config.t()
  def config(options \\ []), do: Config.new!(options)

  @doc """
  Returns a child specification that runs a named ImagePipe instance.

  Start the instance in your application's supervision tree, before the
  endpoint that mounts it. Its options are evaluated when the application
  starts, so they can read environment variables:

      children = [
        {ImagePipe,
         name: MyApp.Images,
         sources: [...],
         cache: [root: "/var/cache/image_pipe/processed", max_size_bytes: 5_000_000_000]},
        MyAppWeb.Endpoint
      ]

  Mount it with the `:instance` option of `ImagePipe.Plug`, and pass its name
  to `run/4`, `write/5`, `validate/2`, and `url_config/1`.

  A configuration with `cache` or `max_remembered_originals` must be used
  through an instance, which starts the processes that track the cache's
  size and the remembered originals.
  An `ImagePipe.Plug` mount without `:instance`, and `run/4` with a
  configuration from `config/1`, raise `ArgumentError` for such a
  configuration.
  [Caching processed images](caching-processed-images.md) covers setting up a
  cache.

  ## Options

  #{NimbleOptions.docs(ImagePipe.Instance.options_schema())}

  Every option of `config/1` is accepted too. Invalid options raise
  `ArgumentError` when the child specification is built, before the
  instance starts.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(options), do: ImagePipe.Instance.child_spec(options)

  @doc """
  Returns the URL settings a configuration or a running instance serves, for
  building URLs with `ImagePipe.URL.new/1`.

      MyApp.Images
      |> ImagePipe.url_config()
      |> ImagePipe.URL.new()
      |> ImagePipe.URL.group(resize: [width: 400])
      |> ImagePipe.URL.url!("images/cat.jpg")

  The result carries the configuration's presets, request defaults, and
  watermark settings as its `:validate_against` option, so
  `ImagePipe.URL.validate/1` and `ImagePipe.URL.url/3` check plans against
  them.

  Raises `ArgumentError` when no instance with the name is running.
  """
  @spec url_config(Config.t() | atom()) :: ImagePipe.URL.Config.t()
  def url_config(%Config{url: url}), do: url
  def url_config(name) when is_atom(name), do: Config.fetch_instance!(name).url

  @doc """
  Checks a builder's plan as this configuration would serve it.

  Applies request defaults and presets, including the preset lookup, then
  checks the request, its output policy, and its watermark sources. Returns
  `{:ok, warnings}`, the `ImagePipe.Plan.Spec.Issue` warnings for options
  `run/4` would ignore and for mistakes the builder repaired, or the error
  `run/4` would return, without reading a source or accessing a cache.
  """
  @spec validate(Config.t() | atom(), ImagePipe.URL.t()) ::
          {:ok, [ImagePipe.Plan.Spec.Issue.t()]} | {:error, term()}
  def validate(config, builder), do: ImagePipe.Run.validate(resolve(config), builder)

  @doc """
  Runs a builder's plan on an image and returns the encoded result.

      builder =
        ImagePipe.URL.new()
        |> ImagePipe.URL.group(resize: [width: 400])
        |> ImagePipe.URL.output(format: :webp)

      {:ok, result} = ImagePipe.run(ImagePipe.config(), builder, {:file, "photos/cat.jpg"})
      result.content_type
      #=> "image/webp"

  `config` comes from `config/1`, or is the name of a running instance. A
  configuration with a cache must be passed by its instance's name.
  Presets and request defaults come from `config`, as for a request to an
  `ImagePipe.Plug` mount. The builder's own URL configuration isn't used.
  Matching source bytes, plans, settings, and `Accept` preferences give the
  same result as an HTTP request.

  ## Inputs

    * `{:source, source}` - a source the configuration's
      [configured sources](sources.md#routing-image-paths-to-sources) resolve, as for an HTTP
      request: a path, an HTTP(S) URL such as
      `"https://assets.example.com/cat.jpg"`, an S3 identifier, or a custom
      scheme. Pass the source without the `src/` marker or the URL escaping
      of the request path. The source's network, redirect, and timeout
      policies apply. These inputs use the configuration's
      caches, so `run/4` and HTTP requests reuse each other's stored copies
      when the plan, `Accept` preferences, and request inputs match.
    * `{:file, path}` - a local file, by absolute path or relative to the
      current working directory. Symlinks are followed, and the path must
      end at a regular file. The path isn't confined to a directory. Use a
      `{:source, path}` with an `ImagePipe.Source.File` source for that.
    * `{:binary, bytes}` - an encoded image in memory, such as an upload.

  `{:file, path}` and `{:binary, bytes}` inputs are never cached. Every input
  is subject to `:max_body_bytes`, `:max_input_pixels`, and
  `:max_input_frames`.

  ## Options

  Every option of `config/1` overrides the configuration for this call, such
  as `max_input_pixels: 50_000_000`. Invalid options raise `ArgumentError`.
  An instance name takes the same options, except `:cache` and
  `:max_remembered_originals`, which belong to the instance and raise
  `ArgumentError`.
  `run/4` and `write/5` also take:

  #{ImagePipe.Run.options_docs()}

  The builder's request controls behave as in a URL. `cachebuster` selects a
  separate stored copy. `expires` is compared with the configuration's
  `:clock`, and a plan is still valid at its exact `expires` second.
  `filename`, `attachment`, and `debug` don't change the result.
  A plan with `priority: :low` waits for spare capacity in the
  [processing pool](processing-controls.md#low-priority-requests).
  The result of a plan with `transient: true` isn't stored in the cache.

  Options that have no effect, such as `fit: :cover` without a width or
  height, are ignored. The `[:request, :ignored_options]`
  [telemetry event](telemetry-events.md#request-ignored_options) reports the
  ones the builder sets.

  ## Return values

  Returns `{:ok, %ImagePipe.Result{}}`, or `{:error, reason}`:

    * `{:invalid_request, issues}` - an option is unknown or has an invalid
      value, the builder's options don't combine, or it names an unknown
      preset or watermark. `issues` is a list of
      `ImagePipe.Plan.Spec.Issue`.
    * `:expired` - the plan's `expires` time has passed.
    * `{:invalid_output, reason}` - the output options can't be combined,
      such as `color_profile: {:convert, :srgb}` with `hdr: :preserve`.
    * `{:unsupported_output_format, format}` - no encoder for the format.
    * `{:detector, reason}` - detection is required and `reason` is
      `:unavailable` or `:not_ready`, or the plan names detection classes
      the detector lacks (`{:unknown_classes, names}`).
    * `{:preset, reason}` - the configuration's preset lookup failed:
      `:lookup_unavailable` or `:invalid_definition`.
    * `{:invalid_source, reason}` - the input isn't one of the tuples above,
      the source isn't valid UTF-8, or the source or a `watermark_source` in
      the plan can't be parsed.
    * `{:source, reason}` - the source or a watermark source couldn't be
      read, such as `{:source, :enoent}` for a missing file,
      `{:source, :not_found}` for a path no configured source matches, or
      `{:source, :body_too_large}`.
    * `{:input_limit, reason}` - the decoded image exceeds
      `:max_input_pixels` or `:max_input_frames`.
    * `{:page_out_of_range, page, pages}` - the builder's `page` doesn't
      exist in the original.
    * `{:decode, reason}` - the input isn't an image ImagePipe can decode.
    * `{:transform, reason}` - processing failed, such as a `region`
      outside the image.
    * `{:encode, reason}` or `{:encode, exception, stacktrace}` - encoding
      failed.
    * `{:processing, reason}` - the processing pool rejected or stopped the
      work, such as `:overloaded`, `:queue_timeout`, or `:timeout`.

  The checks that don't need the image run first, so `{:invalid_request, _}`,
  `:expired`, `{:invalid_output, _}`, `{:unsupported_output_format, _}`,
  `{:detector, _}`, and `{:preset, _}` return before any source is read. Errors raised by
  transform code propagate.

  ## Resources

  The result is complete when `run/4` returns, and holds no open file,
  source, or image. Source resources are closed before `run/4` returns, on
  success and on failure. The result is held in memory, so running large
  outputs concurrently needs memory for each complete result.
  """
  @spec run(
          Config.t() | atom(),
          ImagePipe.URL.t(),
          {:file | :binary | :source, binary()},
          keyword()
        ) :: {:ok, ImagePipe.Result.t()} | {:error, term()}
  def run(config, builder, input, options \\ []),
    do: ImagePipe.Run.run(resolve(config), builder, input, options)

  @doc """
  Runs a builder's plan like `run/4`, then writes the result to `path`.

      {:ok, result} =
        ImagePipe.write(ImagePipe.config(), builder, {:binary, upload}, "thumbs/cat.webp")

  Takes the same inputs and options, and returns the same result, as
  `run/4`. The file holds `result.data`, with an `:info` result written as
  JSON. An existing file is overwritten.

  The output format comes from the plan or from `:accept`, never from the
  file name, so `"cat.jpg"` can hold WebP. Set `format:` with
  `ImagePipe.URL.output/2` to match the file name.

  Returns `run/4`'s errors, or `{:error, {:destination, reason}}` when the
  file can't be written, such as `{:destination, :enoent}` for a missing
  directory. The file is written after source resources are closed.
  """
  @spec write(
          Config.t() | atom(),
          ImagePipe.URL.t(),
          {:file | :binary | :source, binary()},
          Path.t(),
          keyword()
        ) :: {:ok, ImagePipe.Result.t()} | {:error, term()}
  def write(config, builder, input, path, options \\ []),
    do: ImagePipe.Run.write(resolve(config), builder, input, path, options)

  @doc """
  Reports the bytes and entries a running instance's cache holds, its hits
  and misses since the VM started, and how many originals the instance
  remembers.

      ImagePipe.cache_stats(MyApp.ImagePipe)
      #=> %{
      #=>   output: %{bytes: 812_345_678, entries: 5120, max_bytes: 1_073_741_824,
      #=>             max_entries: 65_536, counting?: false, hits: 9120,
      #=>             misses: 1310, read_errors: 0, write_errors: 0,
      #=>             remembered_entries: 3100,
      #=>             max_remembered_entries: 21_474, remembered_bytes: 41_943_040,
      #=>             max_remembered_bytes: 67_108_864, available: true, refused: false},
      #=>   originals: %{entries: 4800, max_entries: 21_474}
      #=> }

  The map has an `:originals` entry, and an `:output` entry when the
  `cache` option is set. Raises `ArgumentError` when no instance with the
  name is running.

  A cache whose `root` another node [owns](cache.md#cache-root-owner-file)
  isn't used by this node. Its entry has only `refused: true` and
  `:max_bytes`.

  A cache whose process is restarting, or busy for more than a second, can't
  report its size. Its entry has `available: false`, `refused: false`,
  `:max_bytes`, `:hits`, `:misses`, `:read_errors`, and `:write_errors`.

  Every other entry has `available: true`, `refused: false`, and these:

    * `:bytes` and `:entries` - what the cache stores now.
    * `:max_bytes` - the cache's `max_size_bytes`, or the lower cap it set
      after a write found the disk full (see
      [Eviction and startup scan](cache.md#eviction-and-startup-scan)).
    * `:max_entries` - the most entries the cache keeps: its
      `max_size_bytes` divided by its `bytes_per_inode`, or the lower limit
      it set after a write found the disk full. `nil` when `bytes_per_inode` is `0`. See
      [Inodes](cache.md#inodes).
    * `:counting?` - `true` until the cache has counted the entries an
      earlier run left on disk. Until then, `:bytes` and `:entries` leave
      out the ones it hasn't reached.
    * `:hits` and `:misses` - requests since the VM started that found, or
      didn't find, what they needed in the cache. See
      [Usage and hit rate](cache.md#usage-and-hit-rate) for what each cache
      counts.
    * `:read_errors` - stored entries the cache couldn't read, also counted
      as misses.
    * `:write_errors` - images the cache failed to store, for example
      because `root` isn't writable or its disk is full. Each is still
      served.
    * `:remembered_entries` and `:max_remembered_entries` - the entries the
      cache keeps in memory, and its `max_remembered_entries` (see
      [Cache process and restarts](cache.md#cache-process-and-restarts)).
    * `:remembered_bytes` and `:max_remembered_bytes` - the bytes of bodies
      the cache keeps in memory, and its `max_remembered_bytes`.

  The `:originals` entry has `:entries`, the originals the instance
  remembers, and `:max_entries`, its `max_remembered_originals` (see
  [originals and processed images](caching-and-freshness.md#originals-and-processed-images)).

  Each node reports only its own counts.
  """
  @spec cache_stats(atom()) :: %{optional(:output) => map(), optional(:originals) => map()}
  def cache_stats(name) when is_atom(name),
    do: ImagePipe.Cache.stats(Config.fetch_configured!(name).options)

  @doc """
  Reports what responses hold for slow clients across the VM, and the
  limits from `ImagePipe.Settings`:

    * `:buffered_bytes` and `:max_buffered_bytes` - bytes held in memory.
    * `:spooled_bytes` and `:max_spooled_bytes` - bytes in spool files in
      `tmp_dir`.

  A held count can pass its limit by up to one chunk per response. See
  [slow clients](deployment.md#slow-clients).
  """
  @spec delivery_stats() :: %{
          buffered_bytes: non_neg_integer(),
          max_buffered_bytes: non_neg_integer(),
          spooled_bytes: non_neg_integer(),
          max_spooled_bytes: non_neg_integer()
        }
  def delivery_stats do
    %{
      buffered_bytes: Budget.held(:memory),
      max_buffered_bytes: Budget.limit(:memory),
      spooled_bytes: Budget.held(:spool),
      max_spooled_bytes: Budget.limit(:spool)
    }
  end

  # An instance name stands for the configuration the running instance
  # published. It raises when the instance isn't running.
  defp resolve(%Config{} = config), do: config
  defp resolve(name) when is_atom(name), do: Config.fetch_instance!(name)
end
