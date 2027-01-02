defmodule ImagePipe.Config do
  @moduledoc """
  Reusable host configuration shared by the Plug and direct execution.

  Construct with `ImagePipe.config/1`. Configuration owns sources, caches,
  processing defaults, storage partitions, presets, request defaults, and URL
  settings (signing, source encryption, base URL). Inspection excludes its
  values.
  """
  use Boundary,
    top_level?: true,
    deps: [
      ImagePipe.API,
      ImagePipe.Cache,
      ImagePipe.Decode,
      ImagePipe.Format,
      ImagePipe.Plan,
      ImagePipe.Security,
      ImagePipe.Source,
      ImagePipe.Telemetry,
      ImagePipe.Transform,
      ImagePipe.URL
    ],
    exports: []

  alias ImagePipe.API.Presets
  alias ImagePipe.Cache
  alias ImagePipe.Decode
  alias ImagePipe.Format
  alias ImagePipe.Plan.Output.{AvifOptions, JpegOptions, PngOptions, WebpOptions}
  alias ImagePipe.Security
  alias ImagePipe.Source
  alias ImagePipe.Telemetry
  alias ImagePipe.Transform
  alias ImagePipe.URL.Config, as: URLConfig

  @enforce_keys [:options, :raw, :url]
  @derive {Inspect, except: [:options, :raw, :url]}
  defstruct @enforce_keys ++ [instance: nil]

  @type t :: %__MODULE__{
          options: keyword(),
          raw: keyword(),
          url: URLConfig.t(),
          instance: atom() | nil
        }

  @preset_keys [:presets, :request_defaults, :preset_lookup]

  # The URL options are validated by `ImagePipe.URL.Config`, which also owns
  # `:validate_against`; this configuration fills that in itself.
  @url_option_doc Keyword.delete(URLConfig.schema(), :validate_against)
  @url_keys Keyword.keys(@url_option_doc)

  @default_format_quality %{webp: 79, avif: 56}

  # A host's encoder settings win field by field over these.
  @default_encoder_options [
    jpeg_options: %JpegOptions{},
    png_options: %PngOptions{},
    webp_options: %WebpOptions{},
    avif_options: %AvifOptions{effort: 3, subsample_mode: :off}
  ]

  @processing_options [
    sources: [
      type: :any,
      type_doc: "`t:keyword/0`",
      doc: """
      Named sources that originals are read from, as \
      `name: [adapter: module, match: rule, options: [...]]`. See \
      [sources](sources.md#routing-image-paths-to-sources).
      """
    ],
    source_cache_policy: [
      type: :keyword_list,
      doc: """
      Default cache storage and freshness policy for every source. See \
      `ImagePipe.Source.CachePolicy` and \
      [source cache settings](cache.md#source-cache-settings).
      """
    ],
    max_body_bytes: [
      type: :pos_integer,
      default: 10_000_000,
      doc: "Maximum size of an original, in bytes. A larger original fails the request."
    ],
    max_input_pixels: [
      type: :pos_integer,
      default: 40_000_000,
      doc: """
      Maximum pixels of a decoded original. For an animation, counts the \
      frames composited to reach the requested `page`. A larger original \
      fails the request.
      """
    ],
    max_input_frames: [
      type: :pos_integer,
      default: 1_000,
      doc: """
      Maximum frames or pages an original may declare. An original with \
      more fails the request.
      """
    ],
    svg: [
      type: :keyword_list,
      default: [],
      doc: """
      How SVG originals render. Rendering needs the optional \
      `image_pipe_svg` package; without it, SVG originals fail with `415` \
      and setting this option raises.
      """,
      keys: [
        font_dirs: [
          type: {:list, :string},
          default: [],
          doc: """
          Directories searched, with their subdirectories, for the TrueType \
          and OpenType fonts (`.ttf`, `.otf`, `.ttc`, `.otc`) that SVG text \
          renders in. System fonts are never used, so without fonts SVG text \
          isn't drawn. A directory that doesn't exist, or a file that isn't a \
          valid font, raises.
          """
        ],
        fallback_family: [
          type: :string,
          doc: """
          Font family that text renders in when the SVG names a family that \
          isn't loaded, or a generic one such as `sans-serif`. Must be one \
          of the fonts in `:font_dirs`. Without it, that text isn't drawn.
          """
        ],
        max_bytes: [
          type: :pos_integer,
          default: 10_000_000,
          doc: "Maximum size of an SVG original, in bytes. A larger one fails the request."
        ],
        max_render_work: [
          type: :pos_integer,
          default: 100_000_000,
          doc: """
          Maximum estimated work to render an SVG: the pixels its layers, \
          masks, filters, and images process, weighted by how slow each is. \
          The default allows about a second of rendering. A heavier SVG \
          fails the request before it renders.
          """
        ],
        max_render_pixels: [
          type: :pos_integer,
          doc: """
          Maximum pixels, at 4 bytes each, that rendering an SVG can hold in \
          memory at once: the canvas, a layer for each group with opacity, a \
          filter, a clip path, or a mask, the buffers of filters, pattern \
          tiles, and embedded SVGs, and up to four times the pixels of an \
          embedded image while it's decoded. Defaults to four times \
          `:max_input_pixels`, a canvas of the largest size allowed and \
          three layers, which with the default `:max_input_pixels` is about \
          640 MB. An SVG that needs more fails the request before it renders.
          """
        ]
      ]
    ],
    max_result_width: [
      type: :pos_integer,
      default: 8_192,
      doc: "Maximum output width. Larger results are scaled down to fit."
    ],
    max_intermediate_pixels: [
      type: :pos_integer,
      default: 100_000_000,
      doc: """
      Maximum pixels in a decoded frame buffered, downsampled, or delivered during \
      processing. Larger frames fail with `422`. Lazy intermediate frames \
      may be larger when a crop reduces them before those steps.
      """
    ],
    max_blur_work: [
      type: {:or, [:pos_integer, {:in, [:infinity]}]},
      type_doc: "`t:pos_integer/0` or `:infinity`",
      default: 4_000_000_000_000,
      doc: """
      Limit on the work of all `blur`, `progressive-blur`, and `sharpen` steps \
      in a request, across all its groups. Each step counts the pixels of the \
      image it runs on, times (sigma² + 10,000), or (2 × sigma² + 50,000) for \
      a progressive blur. A request over the limit fails with `422`. The \
      default allows any one `blur` on a 2,000,000-pixel image, and a `blur` \
      with a sigma up to 624 on a 10,000,000-pixel image, or a progressive \
      blur up to 418. `:infinity` turns the limit off.
      """
    ],
    max_search_pixels: [
      type: {:or, [:pos_integer, {:in, [:infinity]}]},
      type_doc: "`t:pos_integer/0` or `:infinity`",
      default: 100_000_000,
      doc: """
      Limit on the pixels that `autoquality` and `max-bytes` encode in one \
      request, counting the whole image once for each quality they try. \
      When the next quality would pass the limit, the search stops early. \
      See [Limiting quality search work](deployment.md#limiting-quality-search-work). \
      `:infinity` turns the limit off.
      """
    ],
    max_result_height: [
      type: :pos_integer,
      default: 8_192,
      doc: "Maximum output height. Larger results are scaled down to fit."
    ],
    max_result_pixels: [
      type: :pos_integer,
      default: 40_000_000,
      doc: "Maximum output pixels. Larger results are scaled down to fit."
    ],
    processing_pool: [
      type: {:or, [:atom, :pid]},
      type_doc: "`t:atom/0` or `t:pid/0`",
      doc: """
      A running `ImagePipe.ProcessingPool`, by name or PID, that limits how \
      many images are processed at once. Without one, an `ImagePipe` instance \
      starts its own (see its `:pool` option), and a configuration used \
      without an instance has none. See \
      [limiting concurrent processing](processing-controls.md).
      """
    ],
    auto_avif: [
      type: :boolean,
      default: true,
      doc: "Serve AVIF when the request's `Accept` header lists it."
    ],
    auto_webp: [
      type: :boolean,
      default: true,
      doc: "Serve WebP when the request's `Accept` header lists it."
    ],
    format_order: [
      type: {:custom, __MODULE__, :validate_format_order, []},
      type_doc: "list of `:avif` and `:webp`",
      doc: """
      Which format wins when `Accept` lists both. A format left out of the \
      list comes after the listed ones. The default value is \
      `[:avif, :webp]`.
      """
    ],
    quality: [
      type: {:in, 1..100},
      type_doc: "`t:pos_integer/0`",
      default: 80,
      doc: "Encoder quality, `1..100`, for formats without a `:format_quality`."
    ],
    format_quality: [
      type: {:custom, __MODULE__, :validate_format_quality, []},
      type_doc: "map of `t:atom/0` to `t:pos_integer/0`",
      default: @default_format_quality,
      doc: """
      Quality per output format, `1..100`. Each format it sets replaces \
      that format's default. A request's `q` replaces this table, and its \
      `format-q` replaces the entries for the formats it lists. See \
      [`format-q`](processing/output.md#format-q).
      """
    ],
    strip_metadata: [
      type: :boolean,
      default: true,
      doc: "Remove EXIF, XMP, and other optional metadata from the output."
    ],
    keep_copyright: [
      type: :boolean,
      default: true,
      doc: "Keep copyright and artist fields when stripping metadata."
    ],
    stripped_dpi: [
      type: {:in, 1..65_535},
      type_doc: "`t:pos_integer/0`",
      default: 72,
      doc: """
      Density written to the output, `1..65535`, when metadata is stripped \
      and the request has no `dpi`.
      """
    ],
    strip_color_profile: [
      type: :boolean,
      default: true,
      doc: """
      Convert the output to sRGB (or gray) and leave out the original's ICC \
      profile. `false` keeps the original's profile.
      """
    ],
    preserve_hdr: [
      type: :boolean,
      default: false,
      doc: """
      Keep high bit depth in output formats that support it.
      """
    ],
    # An SVG served unchanged would reach browsers unsanitized.
    skip_processing_formats: [
      type: {:list, {:in, Format.source_formats() -- [:svg]}},
      type_doc: "list of `t:atom/0`",
      default: [],
      doc: """
      Original formats, such as `[:gif]`, served unchanged instead of \
      processed when the request names no other `format` and draws no \
      watermark. The unchanged original keeps its metadata, including any \
      location data, and only `:max_body_bytes` limits it. See \
      [formats](processing/output.md#format).
      """
    ],
    autoquality: [
      type: :boolean,
      default: false,
      doc: """
      Picks each image's quality to meet `:autoquality_target` by \
      encoding and scoring several qualities. A request can turn it on or \
      off and set its own target with \
      [`autoquality`](processing/output.md#autoquality).
      """
    ],
    autoquality_target: [
      type: {:custom, __MODULE__, :validate_autoquality_target, []},
      type_doc: "`t:number/0`",
      default: 75,
      doc: """
      The SSIMULACRA2 score auto-quality aims for, above `0` and up to \
      `100`.
      """
    ],
    jpeg_options: [
      type: {:custom, __MODULE__, :validate_encoder_options, [JpegOptions]},
      type_doc: "`t:keyword/0`",
      doc: """
      Default JPEG encoder settings, as a keyword list with the fields \
      of the `jpeg_options:` option of `ImagePipe.URL.output/2`, such as \
      `[interlace: true]`. A request's settings win field by field. See \
      [encoder options](processing/output.md#encoder-options) and the \
      builder names in \
      [URL option names](`ImagePipe.URL#module-url-option-names`).
      """
    ],
    png_options: [
      type: {:custom, __MODULE__, :validate_encoder_options, [PngOptions]},
      type_doc: "`t:keyword/0`",
      doc: "Default PNG encoder settings, as for `:jpeg_options`."
    ],
    webp_options: [
      type: {:custom, __MODULE__, :validate_encoder_options, [WebpOptions]},
      type_doc: "`t:keyword/0`",
      doc: "Default WebP encoder settings, as for `:jpeg_options`. `:effort` defaults to `4`."
    ],
    avif_options: [
      type: {:custom, __MODULE__, :validate_encoder_options, [AvifOptions]},
      type_doc: "`t:keyword/0`",
      doc:
        "Default AVIF encoder settings, as for `:jpeg_options`. `:effort` defaults to `3` and `:subsample_mode` to `:off`."
    ],
    detector: [
      type: {:or, [{:in, [:default, nil]}, :atom]},
      type_doc: "`:default`, `nil`, or `t:module/0`",
      default: :default,
      doc: """
      The detector for face and object detection. `:default` uses the \
      built-in detector when its dependencies are installed, `nil` turns \
      detection off, and a module uses a custom detector. See \
      [enabling detection](enabling-detection.md).
      """
    ],
    detector_required: [
      type: :boolean,
      default: false,
      doc: """
      Fail requests that ask for detection when it can't run: `501` when \
      the detector can't detect the requested classes in this build, `503` \
      when its models aren't downloaded, and `500` when detection fails. \
      With `false`, the crop falls back to attention cropping. \
      `anchor=smart-face` always falls back. With `true`, `ImagePipe.config/1` \
      raises `ArgumentError` when the detector can't detect any class.
      """
    ],
    telemetry_prefix: [
      type: {:custom, __MODULE__, :validate_telemetry_prefix, []},
      type_doc: "list of `t:atom/0`",
      default: Telemetry.default_prefix(),
      doc: "Prefix of every telemetry event name. See [telemetry](telemetry.md)."
    ],
    clock: [
      type: {:custom, __MODULE__, :validate_clock, []},
      type_doc: "`(-> integer())`",
      doc: """
      Returns the current Unix time in seconds, for checking a URL's \
      `expires`. The system clock by default.
      """
    ]
  ]

  @schema NimbleOptions.new!(
            [
              allow_unsigned: [
                type: :boolean,
                default: false,
                doc: """
                Serve unsigned URLs when `:keys` is empty. Without `:keys`, an \
                `ImagePipe.Plug` mount raises `ArgumentError` on a request \
                unless this is `true`. Serve public traffic with signed URLs, \
                and set this only for a mount that nothing outside a private \
                network can reach. Running a plan with `ImagePipe.run/4` or \
                `ImagePipe.write/5` checks no URL, so it needs neither `:keys` \
                nor this option. See \
                [signing URLs](signing-urls.md).
                """
              ],
              client_presets: [
                type: {:list, :string},
                default: [],
                doc: """
                Presets defined in `:presets` that a client may add to a signed \
                URL by writing `preset=<name>/` before its `sig=` segment, without \
                a new signature. Presets with several groups \
                ([pipeline presets](presets.md#single-group-and-pipeline-presets)) \
                can't be listed. Needs `:keys`. \
                See [letting clients choose a preset](signing-urls.md#let-clients-choose-a-preset).
                """
              ]
            ] ++
              @processing_options ++
              [
                cache: [
                  type: :keyword_list,
                  type_doc: "keyword list",
                  doc: """
                  Cache for processed images, stored on disk, such as \
                  `[root: "/var/cache/image_pipe/processed", max_size_bytes: 5_000_000_000]`. \
                  Takes the options of `ImagePipe.Cache.FileSystem`, and needs an \
                  instance (see `ImagePipe.child_spec/1`). See \
                  [caching processed images](caching-processed-images.md). Off by \
                  default.
                  """
                ],
                max_remembered_originals: [
                  type: :pos_integer,
                  doc: """
                  How many originals an instance remembers in memory: a local \
                  file's hash, or the cache headers of an image from an origin. A \
                  remembered local file isn't read and hashed again while it's \
                  unchanged, and the processed images of an image from an origin are \
                  served without downloading the original again. When the limit is \
                  reached, originals that weren't used recently are forgotten first. \
                  Defaults to one for each 50 KB of `:cache`'s `:max_size_bytes` \
                  (100,000 for 5 GB), at most 200,000, and to 10,000 when that is \
                  less or there's no `:cache`. When the node runs under a cgroup \
                  memory limit, as in a container, the default is at most one for \
                  each 20 KB of that limit (50,000 for 1 GB), still at least 10,000. Each takes about 1 KB for a local file \
                  and about 1.4 KB for an image from an origin, so 100,000 take \
                  100–140 MB. Needs an instance (see `ImagePipe.child_spec/1`).
                  """
                ],
                vary_on: [
                  type: {:list, {:custom, __MODULE__, :validate_vary_on, []}},
                  type_doc: "list of `{:header, name}` or `{:cookie, name}`",
                  default: [],
                  doc: """
                  Request headers and cookies whose values select separate cached \
                  copies of processed images, such as `[{:header, "x-tenant"}]`. \
                  The headers are added to the response's `Vary`, and a cookie makes \
                  `:auto` and `:validators` responses private. They aren't sent to \
                  the source, don't change the image, and don't select a different \
                  cached original. See [Vary](cdn-http-cache.md#vary).
                  """
                ],
                watermarks: [
                  type:
                    {:map, {:custom, __MODULE__, :validate_watermark_name, []}, :keyword_list},
                  type_doc: "map of `t:atom/0` to `t:keyword/0`",
                  default: %{},
                  doc: """
                  Named watermark images that requests select with `wm=name`, as \
                  `%{logo: [source: "brand/logo.png", opacity: 0.6]}`. Names match \
                  `[a-z0-9_-]+`. `:source` is an image path that a configured source \
                  serves. `:opacity`, above `0` and at most `1`, defaults to `1` and \
                  multiplies the request's `wm-opacity`. See \
                  [watermarks](processing/watermark.md).
                  """
                ],
                presets: [
                  type: {:map, :string, :any},
                  type_doc: "map of `t:String.t/0` to fragment or `ImagePipe.URL` builder",
                  default: %{},
                  doc: """
                  Named sets of options that URLs select with `preset=name`, as URL \
                  fragments such as `%{"card" => "w=400/h=300/fit=cover"}` or \
                  `ImagePipe.URL` builders. See [defining presets](defining-presets.md).
                  """
                ],
                request_defaults: [
                  type: :any,
                  type_doc: "fragment or `ImagePipe.URL` builder",
                  doc: """
                  Options applied to the first group of every request, before presets \
                  and the request's own options. One group, with no `preset`.
                  """
                ],
                preset_lookup: [
                  type: {:custom, __MODULE__, :validate_preset_lookup, []},
                  type_doc: "`{module, keyword}`",
                  doc: """
                  Looks up preset names that `:presets` doesn't define, per request. \
                  See `ImagePipe.PresetLookup` and \
                  [storing presets in a database](storing-presets-in-a-database.md).
                  """
                ]
              ]
          )

  @doc false
  # The option list for `ImagePipe.config/1`. The URL options are validated
  # before the schema, so they are documented here.
  def options_docs, do: NimbleOptions.docs(@url_option_doc ++ @schema.schema)

  @doc false
  @spec new!(keyword()) :: t()
  def new!(options) do
    known_options!(options)
    {url_options, remaining} = Keyword.split(options, @url_keys)
    url = URLConfig.new!(url_options)
    resolved = remaining |> Cache.validate_config!() |> Source.validate_config!()

    case NimbleOptions.validate(resolved, @schema) do
      {:ok, validated} ->
        {preset_options, validated} = Keyword.split(validated, @preset_keys)

        validated =
          validated
          |> Keyword.put_new(:clock, &__MODULE__.system_time/0)
          |> Keyword.update!(:watermarks, &watermarks!(&1, validated))

        watermarks = Map.keys(Keyword.fetch!(validated, :watermarks))
        {presets, validate_against} = presets!(preset_options, watermarks)
        validate_against = Map.put(validate_against, :watermarks, watermarks)

        url = URLConfig.put_validate_against(url, validate_against)
        concealed_watermarks!(presets, url)
        client_presets!(validated, presets, url)

        resolved =
          validated
          |> Keyword.update!(
            :svg,
            &Decode.svg_config!(
              &1,
              Keyword.has_key?(options, :svg),
              Keyword.fetch!(validated, :max_input_pixels)
            )
          )
          |> processing!()
          |> Keyword.merge(url.options)
          |> Keyword.merge(presets)

        %__MODULE__{options: resolved, raw: options, url: url}

      {:error, error} ->
        raise ArgumentError, "invalid ImagePipe configuration: #{Exception.message(error)}"
    end
  end

  # The URL options are split off before the schema validates the rest, so the
  # schema's own unknown-option error would leave them out of the valid list.
  defp known_options!(options) do
    known = @url_keys ++ Keyword.keys(@schema.schema)
    keys = Keyword.keys(options)

    case keys |> Enum.reject(&(&1 in known)) |> Enum.uniq() do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "invalid ImagePipe configuration: unknown options #{inspect(unknown)}, " <>
                "valid options are: #{inspect(known)}"
    end

    case Enum.uniq(keys -- Enum.uniq(keys)) do
      [] ->
        :ok

      duplicates ->
        raise ArgumentError,
              "invalid ImagePipe configuration: duplicate options #{inspect(duplicates)}"
    end
  end

  # Compiles static presets and request defaults; returns the resolved options
  # and the builder's view of them for `ImagePipe.url_config/1`.
  defp presets!(options, watermarks) do
    presets =
      Map.new(Keyword.fetch!(options, :presets), fn {name, value} -> {name, plan(value)} end)

    case Presets.compile(presets, plan(options[:request_defaults]), watermarks) do
      {:ok, compiled} ->
        lookup = lookup_options(options)

        {[presets: compiled.presets, request_defaults: compiled.request_defaults] ++ lookup,
         Map.put(compiled, :lookup?, lookup != [])}

      {:error, message} ->
        raise ArgumentError, "invalid ImagePipe configuration: #{message}"
    end
  end

  # Only static presets, so that a name no signature covers never reaches the
  # preset lookup. A pipeline preset can't stand beside the signed part's
  # group options, so it can't be a client preset.
  defp client_presets!(options, presets, url) do
    case Keyword.fetch!(options, :client_presets) do
      [] ->
        :ok

      names ->
        if Keyword.fetch!(url.options, :keys).values == [] do
          raise ArgumentError,
                "invalid ImagePipe configuration: client_presets needs :keys, " <>
                  "since it lets clients add presets to signed URLs"
        end

        case Enum.reject(names, &Map.has_key?(presets[:presets], &1)) do
          [] ->
            :ok

          missing ->
            raise ArgumentError,
                  "invalid ImagePipe configuration: client_presets names presets " <>
                    "that :presets doesn't define: #{inspect(missing)}"
        end

        case Enum.filter(names, &(map_size(presets[:presets][&1].groups) > 1)) do
          [] ->
            :ok

          pipelines ->
            raise ArgumentError,
                  "invalid ImagePipe configuration: client_presets names " <>
                    "#{inspect(pipelines)}, which are pipeline presets (with several " <>
                    "groups). A client preset must have one group"
        end
    end
  end

  # A static wm-enc is decrypted on every request that uses it, so one the
  # source encryption keys can't decrypt would answer each of them with an
  # error.
  defp concealed_watermarks!(presets, url) do
    for {owner, groups} <- preset_owners(presets),
        %{watermark_token: token} when is_binary(token) <- groups do
      concealed_watermark!(owner, token, url.options)
    end

    :ok
  end

  defp concealed_watermark!(owner, token, options) do
    case Security.decrypt_source(token, options) do
      {:ok, _source} ->
        :ok

      {:error, :source_encryption_disabled} ->
        raise ArgumentError,
              "invalid ImagePipe configuration: #{owner} uses wm-enc, which needs source_encryption_keys"

      {:error, :invalid_concealed_source} ->
        raise ArgumentError,
              "invalid ImagePipe configuration: #{owner} has a wm-enc token that " <>
                "source_encryption_keys can't decrypt"
    end
  end

  # Each owner's group option maps: the request defaults' groups, and every
  # layer of a compiled preset.
  defp preset_owners(presets) do
    defaults =
      case Keyword.fetch!(presets, :request_defaults) do
        nil -> []
        %{groups: groups} -> [{"request_defaults", Map.values(groups)}]
      end

    named =
      for {name, preset} <- presets[:presets],
          do: {~s(preset "#{name}"), preset.groups |> Map.values() |> Enum.concat()}

    defaults ++ named
  end

  defp lookup_options(options) do
    case options[:preset_lookup] do
      nil -> []
      lookup -> [preset_lookup: lookup]
    end
  end

  defp plan(%ImagePipe.URL{plan: plan}), do: {:plan, plan}
  defp plan(value), do: value

  @doc false
  def validate_preset_lookup({module, options}) when is_atom(module) and is_list(options) do
    with {:module, _module} <- Code.ensure_loaded(module),
         true <- function_exported?(module, :validate_options, 1),
         true <- function_exported?(module, :fetch, 2) do
      case module.validate_options(options) do
        {:ok, options} when is_list(options) ->
          {:ok, {module, options}}

        {:error, reason} ->
          {:error, "preset_lookup options are invalid: #{inspect(reason)}"}

        _invalid ->
          {:error,
           "#{inspect(module)}.validate_options/1 must return {:ok, keyword} or {:error, reason}"}
      end
    else
      _missing -> {:error, "#{inspect(module)} does not implement ImagePipe.PresetLookup"}
    end
  end

  def validate_preset_lookup(_lookup),
    do: {:error, "expected a {module, options} tuple implementing ImagePipe.PresetLookup"}

  @doc false
  # A cache runs only on an instance, which starts its processes, so a
  # configuration with one must come from an instance.
  @spec reject_caches_without_instance!(t()) :: t()
  def reject_caches_without_instance!(%__MODULE__{instance: nil} = config) do
    if Keyword.get(config.options, :cache) != nil or
         Keyword.has_key?(config.raw, :max_remembered_originals) do
      raise ArgumentError,
            "a configuration with cache or max_remembered_originals must " <>
              "be used through an ImagePipe instance: start {ImagePipe, name: ..., ...}, " <>
              "then mount it with ImagePipe.Plug's :instance option or pass its name to run/4"
    end

    config
  end

  def reject_caches_without_instance!(%__MODULE__{} = config), do: config

  @doc false
  # Supervised instances store their configuration here, keyed by name, so
  # mounts can look it up per request.
  @spec publish(atom(), t()) :: :ok
  def publish(name, config), do: :persistent_term.put({__MODULE__, name}, config)

  @doc false
  @spec unpublish(atom()) :: :ok
  def unpublish(name) do
    _erased? = :persistent_term.erase({__MODULE__, name})
    :ok
  end

  @doc false
  @spec fetch_instance!(atom()) :: t()
  def fetch_instance!(name) do
    config = published!(name)
    %{config | options: drop_refused(config.options)}
  end

  @doc false
  # The configuration the instance published, with every cache it configures,
  # including ones another node holds.
  @spec fetch_configured!(atom()) :: t()
  def fetch_configured!(name), do: published!(name)

  @doc false
  # Requests run without the caches whose root another node holds. A root
  # can be refused after a configuration is built, so each request through an
  # instance drops them.
  @spec drop_refused(keyword()) :: keyword()
  def drop_refused(options), do: Cache.drop_refused(options)

  defp published!(name) do
    case :persistent_term.get({__MODULE__, name}, nil) do
      nil -> raise ArgumentError, "ImagePipe instance #{inspect(name)} is not running"
      config -> config
    end
  end

  # Options that set up the instance's processes and tables.
  @instance_keys [:cache, :max_remembered_originals]

  @doc false
  @spec override(t(), keyword()) :: t()
  def override(%__MODULE__{} = config, []), do: config

  def override(%__MODULE__{instance: nil} = config, options),
    do: new!(Keyword.merge(config.raw, options))

  # The caches and the table of remembered originals belong to the instance,
  # so an instance's configuration can't override them.
  def override(config, options) do
    if Enum.any?(@instance_keys, &Keyword.has_key?(options, &1)) do
      raise ArgumentError,
            "cache and max_remembered_originals belong to the instance " <>
              "#{inspect(config.instance)} and can't be overridden per call"
    end

    overridden = new!(Keyword.merge(config.raw, options))

    %{
      overridden
      | instance: config.instance,
        options:
          Keyword.merge(
            overridden.options,
            Keyword.take(config.options, [
              :source_records,
              :watermark_bytes,
              :max_remembered_originals
            ])
          )
    }
  end

  @watermark_schema NimbleOptions.new!(
                      source: [type: :string, required: true],
                      opacity: [type: {:custom, __MODULE__, :validate_opacity, []}, default: 1.0]
                    )

  @doc false
  # `unset` is the URL value that clears a watermark.
  def validate_watermark_name(:unset),
    do: {:error, "watermark name unset is reserved"}

  def validate_watermark_name(name) when is_atom(name) and not is_nil(name) do
    case Regex.match?(~r/\A[a-z0-9_-]+\z/, Atom.to_string(name)) do
      true -> {:ok, name}
      false -> {:error, "expected watermark names matching [a-z0-9_-]+, got: #{inspect(name)}"}
    end
  end

  def validate_watermark_name(name),
    do: {:error, "expected watermark names as atoms, got: #{inspect(name)}"}

  @doc false
  # The processing options with their defaults, which the server's
  # configuration reference documents.
  def processing_schema, do: @processing_options

  @doc false
  def system_time, do: System.os_time(:second)

  # The format qualities merge over the default table, and the encoder
  # settings over their defaults. The detector is resolved once here.
  defp processing!(options) do
    options =
      @default_encoder_options
      |> Enum.reduce(options, fn {key, default}, options ->
        Keyword.update(options, key, default, &default.__struct__.merge(default, &1))
      end)
      |> Keyword.update!(:format_quality, &Map.merge(@default_format_quality, &1))
      |> Keyword.update!(:detector, &Transform.resolve_detector/1)

    validate_detector!(Keyword.fetch!(options, :detector))
    validate_detector_required!(options)
    options
  end

  defp validate_detector!(nil), do: :ok

  defp validate_detector!(detector) do
    callbacks =
      Transform.Detector.behaviour_info(:callbacks) --
        Transform.Detector.behaviour_info(:optional_callbacks)

    # `ensure_compiled/1` waits for a detector the compiler is still building,
    # as when a module attribute holds a mount's config.
    if not (match?({:module, _}, Code.ensure_compiled(detector)) and
              Enum.all?(callbacks, fn {name, arity} ->
                function_exported?(detector, name, arity)
              end)) do
      raise ArgumentError,
            "invalid ImagePipe configuration: detector: #{inspect(detector)} " <>
              "does not implement ImagePipe.Transform.Detector"
    end
  end

  # Requests check availability per class, so a detector that can run any of
  # its classes may be required.
  defp validate_detector_required!(options) do
    if Keyword.fetch!(options, :detector_required) and
         not detects_any_class?(Keyword.fetch!(options, :detector)) do
      raise ArgumentError,
            "invalid ImagePipe configuration: detector_required: " <>
              "the detector is not available in this build"
    end
  end

  defp detects_any_class?(nil), do: false

  defp detects_any_class?(detector),
    do: Enum.any?(detector.supported_classes([]), &detector.available?(classes: [&1]))

  @doc false
  def validate_format_quality(qualities) when is_map(qualities) do
    case Enum.reject(qualities, fn {format, quality} ->
           Format.output_format?(format) and quality in 1..100
         end) do
      [] -> {:ok, qualities}
      [{format, quality} | _rest] -> {:error, format_quality_error(format, quality)}
    end
  end

  def validate_format_quality(qualities),
    do: {:error, "expected a map of output format to quality, got: #{inspect(qualities)}"}

  defp format_quality_error(format, quality) do
    if Format.output_format?(format),
      do: "expected #{inspect(format)} quality in 1..100, got: #{inspect(quality)}",
      else: "unsupported format #{inspect(format)}"
  end

  @doc false
  def validate_autoquality_target(target) when is_number(target) and target > 0 and target <= 100,
    do: {:ok, target}

  def validate_autoquality_target(target),
    do: {:error, "expected a number above 0 and up to 100, got: #{inspect(target)}"}

  @doc false
  def validate_clock(clock) when is_function(clock, 0), do: {:ok, clock}
  def validate_clock(_clock), do: {:error, "expected a zero-arity function"}

  @doc false
  def validate_telemetry_prefix([_ | _] = prefix) do
    if Enum.all?(prefix, &is_atom/1),
      do: {:ok, prefix},
      else: {:error, "expected a non-empty list of atoms"}
  end

  def validate_telemetry_prefix(_prefix), do: {:error, "expected a non-empty list of atoms"}

  @doc false
  def validate_encoder_options(options, module) when is_list(options) do
    case NimbleOptions.validate(options, module.schema()) do
      {:ok, options} -> {:ok, struct!(module, options)}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  def validate_encoder_options(_options, _module), do: {:error, "expected a keyword list"}

  @doc false
  def validate_format_order(order) do
    modern_formats = Format.modern_formats()

    with true <- is_list(order),
         true <- order != [],
         true <- Enum.all?(order, &(&1 in modern_formats)),
         true <- length(Enum.uniq(order)) == length(order) do
      {:ok, order}
    else
      false -> format_order_error(order, modern_formats)
    end
  end

  defp format_order_error(order, _modern_formats) when not is_list(order),
    do: {:error, "expected a list of modern format atoms"}

  defp format_order_error([], _modern_formats),
    do: {:error, "expected a non-empty list of modern formats"}

  defp format_order_error(order, modern_formats) do
    if Enum.all?(order, &(&1 in modern_formats)) do
      {:error, "expected distinct formats, got: #{inspect(order)}"}
    else
      {:error, "expected formats from #{inspect(modern_formats)}, got: #{inspect(order)}"}
    end
  end

  @doc false
  def validate_opacity(value) when is_number(value) and value > 0 and value <= 1,
    do: {:ok, value * 1.0}

  def validate_opacity(value),
    do: {:error, "expected a number greater than 0 and at most 1, got: #{inspect(value)}"}

  # Requests name assets by string; each entry's source must reach a mount.
  defp watermarks!(watermarks, options) do
    Map.new(watermarks, fn {name, entry} ->
      entry =
        case NimbleOptions.validate(entry, @watermark_schema) do
          {:ok, entry} -> entry
          {:error, error} -> raise_watermark!(name, Exception.message(error))
        end

      case Source.translate_configured(Keyword.fetch!(entry, :source), options) do
        {:ok, source} ->
          {Atom.to_string(name), %{source: source, opacity: Keyword.fetch!(entry, :opacity)}}

        {:error, _reason} ->
          raise_watermark!(name, "no configured source serves this path")
      end
    end)
  end

  defp raise_watermark!(name, message),
    do: raise(ArgumentError, "invalid ImagePipe configuration: watermark #{name}: #{message}")

  @doc false
  def validate_vary_on({:header, name}) when is_binary(name) and name != "",
    do: {:ok, {:header, name}}

  def validate_vary_on({:cookie, name}) when is_binary(name) and name != "",
    do: {:ok, {:cookie, name}}

  def validate_vary_on(_value),
    do: {:error, "expected {:header, name} or {:cookie, name} with a non-empty string name"}
end
