defmodule ImagePipe.Cache.FileSystem.Store do
  @moduledoc false
  @dialyzer :no_match

  alias ImagePipe.Cache.File, as: CacheFile
  alias ImagePipe.Cache.FileSystem.Admission
  alias ImagePipe.Cache.FileSystem.CheckedDirs
  alias ImagePipe.Cache.FileSystem.Memo
  alias ImagePipe.Cache.FileSystem.PeriodicSweep
  alias ImagePipe.Cache.FileSystem.Policy
  alias ImagePipe.Cache.FileSystem.Root
  alias ImagePipe.Cache.FileSystem.Sweep
  alias ImagePipe.Cache.FileSystem.Writers
  alias ImagePipe.Cache.Key
  alias ImagePipe.RawFile
  alias ImagePipe.SafePath

  # Bump for every change to the stored metadata's shape, including the
  # `ImagePipe.Debug.Info` it can hold (see AGENTS.md). An entry stored under
  # another version is a miss. The sweep checks that stored metadata decodes
  # only when this differs from the version recorded at the cache root, so a
  # shape change without a bump leaves entries it can't read in the cache.
  @metadata_version 3
  @commit_timeout 5_000
  @usage_timeout 1_000
  @options_schema NimbleOptions.new!(
                    root: [
                      required: true,
                      type: {:custom, __MODULE__, :validate_root, []},
                      type_doc: "absolute path (`t:String.t/0`)",
                      doc: """
                      Directory that holds the cache files. Must be an absolute path. \
                      An instance whose root another instance in the VM already uses \
                      raises `ArgumentError` when it starts.
                      """
                    ],
                    max_size_bytes: [
                      required: true,
                      type: :pos_integer,
                      doc: """
                      Cap, in bytes, on the disk the stored entries take. Each entry \
                      counts its body and metadata together, rounded up to whole \
                      4 KiB blocks. Keep it \
                      no larger than the free space on the disk. Writes evict the \
                      entries least worth keeping \
                      to stay under it: those requested least often and quickest to \
                      make for their size. An entry larger than 256 MiB, or a twentieth \
                      of the cap when that is smaller, is stored only if no other \
                      write is in progress when it reaches that size. Other writes are \
                      still stored while it runs.
                      """
                    ],
                    bytes_per_inode: [
                      type: :non_neg_integer,
                      default: 16_384,
                      doc: """
                      Bytes of disk each inode stands for on the cache's file system. \
                      Each entry is one file, so the cache keeps at most \
                      `max_size_bytes` divided by this many entries, and evicts \
                      the entries least worth keeping to store a new one past that. A \
                      cache no larger than its disk then can't use up the disk's \
                      inodes. The default matches ext4 from 512 MiB to 4 TiB, which \
                      `mkfs.ext4` formats with one inode per 16 KiB unless told \
                      otherwise. For another disk, divide its size in bytes \
                      (`df -B1`) by its inodes (`df -i`). `0` sets no limit on \
                      entries, which suits file systems that create inodes as they \
                      need them, such as XFS, btrfs, ZFS, and APFS.
                      """
                    ],
                    max_remembered_entries: [
                      type: :pos_integer,
                      doc: """
                      How many recently served entries the cache keeps in memory, so a \
                      repeated hit doesn't read its metadata from disk. Each takes \
                      about 1.4 KB. \
                      Defaults to one for each 50 KB of `max_size_bytes`, or of the \
                      cgroup memory limit when the node has a smaller one, as in a \
                      container, from 1,000 to 50,000.
                      """
                    ],
                    max_remembered_bytes: [
                      type: :non_neg_integer,
                      default: 64 * 1024 * 1024,
                      doc: """
                      Bytes of recently served bodies of 64 KB or less that the cache \
                      keeps in memory. Once a body is kept, a hit sends it without \
                      reading its file. `0` keeps none, which suits a `root` on a \
                      memory-backed file system such as `tmpfs`, where the bodies \
                      would be held in memory twice.
                      """
                    ]
                  )

  @doc false
  def options_schema, do: @options_schema.schema

  @doc "Returns the supervision tree an instance runs for a filesystem cache."
  def child_spec(opts), do: Root.child_spec(opts)

  @doc false
  def root_dir(opts), do: Keyword.fetch!(opts, :root)

  @doc false
  # The processes a cache runs on a root this node owns: Admission, the
  # registry it's found in, the writers, and the periodic sweep. Admission's
  # startup scan sweeps, so the periodic sweep's first run waits an interval.
  def cache_children(opts) do
    registry_name = registry_name(Keyword.fetch!(opts, :root))
    telemetry = Keyword.take(opts, [:telemetry_prefix])
    sweep = [root_dir(opts), :output, telemetry, registry_name]

    [
      {Registry, keys: :unique, name: registry_name},
      {Admission, admission_options(opts, registry_name)},
      {Writers, opts},
      {PeriodicSweep,
       id: {Sweep, Keyword.fetch!(opts, :root)}, delay_first?: true, sweep: {Sweep, :run, sweep}}
    ]
  end

  @doc false
  # The options Admission.init/1 reads, from cache options: the policy's
  # tuning derived from `:max_size_bytes`, and the registry Admission
  # registers in. Tests and benchmarks that start Admission
  # directly go through this too, and may override the tuning.
  def admission_options(opts, registry_name) do
    opts = Keyword.merge(admission_defaults(opts), opts)

    Keyword.put(opts, :registry, registry_name)
  end

  defp admission_defaults(opts) do
    max_size_bytes = Keyword.fetch!(opts, :max_size_bytes)

    [
      sketch_depth: 4,
      sketch_width: max(4096, div(max_size_bytes, 25_000)),
      aging_sample_size: max(81_920, div(max_size_bytes, 5_000)),
      doorkeeper_cardinality: max(8192, div(max_size_bytes, 12_500)),
      doorkeeper_fpr: 0.01,
      bytes_per_inode: Policy.default_bytes_per_inode(),
      reconcile_batch: 64
    ]
  end

  # Each cache root runs one Registry and Admission. Deriving the Registry
  # name from the root (rather than one global name) lets multiple
  # FileSystem caches coexist in a single VM without clashing
  # on the Registry process name. Roots are static host configuration, so the
  # set of derived atoms is bounded and not driven by request input.
  @doc false
  def registry_name(root) when is_binary(root) do
    suffix =
      :crypto.hash(:sha256, root)
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    Module.concat(ImagePipe.Cache.FileSystem.Registry, suffix)
  end

  # `sighting?: false` reads without counting a hit for admission, for a
  # request that already counted when it missed.
  # `remembered?: false` reads the metadata from disk even when it's in
  # memory, for a request that needs the debug facts the memory leaves out.
  # `decode` builds the entry, without its body, from stored metadata.
  def get(%Key{} = key, opts, sighting?, remembered?, decode) when is_list(opts) do
    case paths(key, opts) do
      {:ok, paths} ->
        case read_entry(paths, remembered?, decode, opts) do
          {:hit, entry, hit} ->
            sight_hit(sighting?, opts, hit)
            {:hit, entry}

          other ->
            other
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp sight_hit(false, _opts, _hit), do: :ok
  defp sight_hit(true, opts, hit), do: maybe_cast_hit(opts, hit)

  # A request missed `key`, so admission counts it as a sighting.
  def miss(%Key{} = key, opts) do
    case lookup_admission(opts) do
      {:ok, pid} -> Admission.miss(pid, key.hash)
      _ -> :ok
    end
  end

  defp maybe_cast_hit(opts, descriptor) do
    case lookup_admission(opts) do
      {:ok, pid} -> Admission.hit(pid, descriptor)
      _ -> :ok
    end
  end

  # The entry is a raw file, so only the process that opens the sink can
  # write, sync and close it: the cache's writer, or a test.
  def open_sink(%Key{} = key, metadata, opts) when is_list(opts) do
    with {:ok, paths} <- paths(key, opts),
         temp_path = temp_path(paths),
         {:ok, io} <-
           in_partition(paths, fn ->
             :file.open(temp_path, [:write, :binary, :exclusive, :raw])
           end)
           |> report_full(opts) do
      {:ok,
       %{
         paths: paths,
         temp_path: temp_path,
         io: io,
         size: 0,
         hash_context: :crypto.hash_init(:sha256),
         metadata: metadata
       }}
    end
  end

  def write_chunk(state, chunk, opts) when is_binary(chunk) do
    case :file.write(state.io, chunk) do
      :ok ->
        {:ok,
         %{
           state
           | size: state.size + byte_size(chunk),
             hash_context: :crypto.hash_update(state.hash_context, chunk)
         }}

      {:error, reason} = error ->
        report_full(error, opts)
        {:error, reason, state}
    end
  end

  def commit_sink(state, opts) when is_map(state) do
    case lookup_admission(opts) do
      {:ok, pid} ->
        commit_bounded(state, pid, opts)

      :unavailable ->
        # Without Admission a write can't be counted, and an uncounted entry
        # would grow the cache past its cap. Nothing has been renamed yet, so
        # clean the temp file and report the write as failed.
        cleanup_sink_state(state)
        {:error, :admission_unavailable}
    end
  end

  # Admission decides once the body is written, before it's synced, so a
  # rejected body is deleted without reaching the disk. The metadata goes
  # after the body, since it holds the body's digest and size, and its
  # length is part of the entry's name, so it's encoded before the decision.
  # Tests shorten the commit's wait with `:commit_timeout`.
  defp commit_bounded(state, pid, opts) do
    timeout = Keyword.get(opts, :commit_timeout, @commit_timeout)
    body_sha256 = finalize_body_sha256(state.hash_context)
    trailer = encode_metadata(state, body_sha256)

    filename =
      entry_filename(
        state.paths.hash,
        body_sha256,
        state.size,
        cost_us(state.metadata),
        byte_size(trailer)
      )

    held = Writers.held()

    case Admission.decide(pid, filename, held, @commit_timeout) do
      {:admit, victims} ->
        commit_admitted(state, {trailer, filename, held, victims}, pid, timeout)

      {:reject, _reason} ->
        cleanup_sink_state(state)
        {:ok, :rejected}

      {:error, _reason} = error ->
        cleanup_sink_state(state)
        error
    end
  end

  defp commit_admitted(state, {trailer, filename, held, victims}, pid, timeout) do
    case prepare_sink_commit(state, trailer) do
      {:ok, prepared} ->
        prepared = Map.merge(prepared, %{held: held, victims: victims})
        admit_commit(prepared, filename, pid, timeout)

      {:error, reason, prepared} ->
        cleanup_sink_state(prepared)
        if full?(reason), do: Admission.out_of_space(pid)
        {:error, reason}
    end
  end

  # A full disk is reported to Admission, which evicts to make room (see
  # Admission.out_of_space/1). Passes `result` through.
  defp report_full({:error, reason} = result, opts) do
    with true <- full?(reason),
         {:ok, pid} <- lookup_admission(opts),
         do: Admission.out_of_space(pid)

    result
  end

  defp report_full(result, _opts), do: result

  defp full?(reason), do: reason in [:enospc, :edquot]

  # Admission owns the prepared file once the commit is sent, and publishes or
  # removes it even after this call times out. It is left here only when
  # Admission is gone.
  defp admit_commit(prepared, filename, pid, timeout) do
    case Admission.commit(pid, prepared, filename, timeout) do
      {:error, :admission_unavailable} = error ->
        cleanup_sink_state(prepared)
        error

      result ->
        result
    end
  end

  @doc false
  # Admission's descriptor of an entry, read back from the filename
  # commit_bounded/3 built.
  def descriptor(filename) do
    {:ok, descriptor} = parse_filename(filename)
    descriptor
  end

  @doc false
  def publish_prepared(prepared, filename) do
    case RawFile.rename(prepared.temp_path, Path.join(prepared.paths.dir, filename)) do
      :ok ->
        :ok

      error ->
        cleanup_sink_state(prepared)
        error
    end
  end

  @doc false
  def discard_prepared(prepared), do: cleanup_sink_state(prepared)

  @doc false
  # Admission can be busy or restarting, so a stats caller gets no usage for
  # that cache rather than an exit. It waits less than a scrape usually does.
  def usage(opts) do
    with {:ok, pid} <- lookup_admission(opts), do: {:ok, Admission.usage(pid, @usage_timeout)}
  catch
    :exit, _reason -> {:error, :admission_unavailable}
  end

  defp lookup_admission(opts) do
    root = Keyword.fetch!(opts, :root)

    case Registry.lookup(registry_name(root), root) do
      [{pid, _}] -> {:ok, pid}
      [] -> :unavailable
    end
  rescue
    # No instance runs this cache, so its Registry isn't started either.
    ArgumentError -> :unavailable
  end

  # The entry reaches the disk before its rename publishes it, so a crash
  # can't leave a published entry at full length with lost blocks. Hits
  # check only the length, which wouldn't catch that.
  defp prepare_sink_commit(state, trailer) do
    with :ok <- :file.write(state.io, trailer),
         :ok <- :file.datasync(state.io),
         :ok <- :file.close(state.io) do
      {:ok, Map.delete(state, :io)}
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  def abort_sink(state, _opts) when is_map(state) do
    cleanup_sink_state(state)
  end

  def validate_options(opts) when is_list(opts) do
    with {:ok, validated_opts} <- validate_known_options(opts),
         :ok <- validate_representative_cache_dir(validated_opts) do
      {:ok, validated_opts}
    end
  end

  defp validate_representative_cache_dir(validated_opts) do
    root = Keyword.fetch!(validated_opts, :root)
    # Probe the directory shape every cache key will use after hash partitioning.
    validate_under_root(root, Path.join(root, "00"))
  end

  defp validate_known_options(opts) do
    case NimbleOptions.validate(opts, @options_schema) do
      {:ok, validated_opts} -> {:ok, validated_opts}
      {:error, error} -> {:error, options_validation_error(error)}
    end
  end

  @doc false
  def validate_root(root) when is_binary(root) do
    if Path.type(root) == :absolute do
      {:ok, Path.expand(root)}
    else
      {:error, "expected absolute path, got: #{inspect(root)}"}
    end
  end

  def validate_root(root), do: {:error, "expected absolute path string, got: #{inspect(root)}"}

  defp options_validation_error(%NimbleOptions.ValidationError{key: unknown_keys})
       when is_list(unknown_keys),
       do: {:unknown_options, Enum.uniq(unknown_keys)}

  defp options_validation_error(%NimbleOptions.ValidationError{key: key, value: nil})
       when key in [:root, :max_size_bytes],
       do: {:missing_required_option, key}

  defp options_validation_error(%NimbleOptions.ValidationError{key: :root, value: root}),
    do: {:invalid_root, root}

  defp options_validation_error(%NimbleOptions.ValidationError{key: key, message: message}),
    do: {:invalid_option, key, message}

  # A hit reads the entry from the memo when it's there: the decoded entry,
  # without its debug facts, and the entry's descriptor. The file isn't
  # opened or stat'ed, since delivery sends the body by path. Every reader
  # handles an entry evicted since: a send fails before any header and
  # looks the entry up again, and an open is a miss.
  defp read_entry(paths, false, decode, _opts), do: read_stored(paths, decode)

  defp read_entry(paths, true, decode, opts) do
    case Memo.get(paths.root, paths.hash) do
      {entry, hit} -> {:hit, %{entry | body: remembered_body(paths, hit, opts)}, hit}
      nil -> read_stored(paths, decode)
    end
  end

  # A small body is sent from memory. One not kept yet is read whole, which
  # takes one file call where sending it by path takes three, and offered to
  # Admission to keep. A body that won't read is left for delivery to find
  # gone or truncated.
  defp remembered_body(paths, hit, opts) do
    path = Path.join(paths.dir, hit.filename)
    size = hit.size_bytes
    length = size + hit.meta_bytes

    with true <- Memo.keeps_body?(paths.root, size),
         nil <- Memo.body(paths.root, paths.hash),
         epoch = Memo.epoch(paths.root, paths.hash),
         {:ok, <<bytes::binary-size(^size), _trailer::binary>> = file}
         when byte_size(file) == length <- RawFile.read(path) do
      with {:ok, pid} <- lookup_admission(opts),
           do: Admission.keep_body(pid, paths.hash, epoch, bytes)

      bytes
    else
      bytes when is_binary(bytes) -> bytes
      _other -> CacheFile.remembered(path, size, length, paths.root, paths.hash)
    end
  end

  defp read_stored(paths, decode) do
    epoch = Memo.epoch(paths.root, paths.hash)

    with {:ok, file, metadata, hit} <- open_entry(paths),
         {:ok, entry} <- decode_open(decode, metadata, file) do
      Memo.remember(paths.root, paths.hash, epoch, {%{entry | debug: nil}, hit})
      {:hit, %{entry | body: file}, hit}
    end
  end

  defp decode_open(decode, metadata, file) do
    case decode.(metadata) do
      {:ok, entry} ->
        {:ok, entry}

      error ->
        CacheFile.close(file)
        error
    end
  end

  # A cold hit takes the entry's name from Admission's table. Until the
  # startup scan has counted the entries, and when the named file has gone,
  # as when a replace renamed another in, the partition is listed instead.
  defp open_entry(paths) do
    case Admission.lookup(paths.root, paths.hash) do
      {:ok, filename} ->
        case open_file(paths.dir, filename) do
          :miss -> open_listed(paths)
          result -> result
        end

      :none ->
        :miss

      :unknown ->
        open_listed(paths)
    end
  end

  defp open_listed(paths) do
    case entry_filenames(paths.dir, paths.hash) do
      [] -> :miss
      [filename] -> open_file(paths.dir, filename)
      filenames -> paths.dir |> newest(filenames) |> then(&open_file(paths.dir, &1))
    end
  end

  # Opens the entry file `filename` in `dir` and reads its metadata, after
  # checking the file's length is the body's and the metadata's.
  defp open_file(dir, filename) do
    {:ok, descriptor} = parse_filename(filename)
    size = descriptor.size_bytes
    path = Path.join(dir, filename)

    with {:ok, file} <- CacheFile.open(path, size, size + descriptor.meta_bytes) do
      case read_trailer(file.io, descriptor) do
        {:ok, metadata} ->
          {:ok, file, metadata, descriptor}

        error ->
          CacheFile.close(file)
          error
      end
    end
  end

  defp read_trailer(io, descriptor) do
    case :file.pread(io, descriptor.size_bytes, descriptor.meta_bytes) do
      {:ok, binary} when byte_size(binary) == descriptor.meta_bytes ->
        decode_metadata(binary, descriptor)

      {:ok, _short} ->
        handle_invalid_metadata(:truncated)

      :eof ->
        handle_invalid_metadata(:truncated)

      {:error, reason} ->
        {:error, {:metadata_read, reason}}
    end
  end

  @doc false
  # The stored metadata of `key`'s entry, with the entry's filename under
  # `:filename`.
  def metadata(%Key{} = key, opts) do
    with {:ok, paths} <- paths(key, opts),
         {:ok, file, metadata, descriptor} <- open_entry(paths) do
      CacheFile.close(file)
      {:ok, Map.put(metadata, :filename, descriptor.filename)}
    end
  end

  @doc false
  # The decoded metadata of the entry file at `path`.
  def read_metadata(path) do
    with {:ok, descriptor} <- parse_filename(Path.basename(path)),
         {:ok, io} <- open_raw(path) do
      try do
        read_trailer(io, descriptor)
      after
        :file.close(io)
      end
    end
  end

  defp open_raw(path) do
    case :file.open(path, [:read, :binary, :raw]) do
      {:ok, io} -> {:ok, io}
      {:error, :enoent} -> :miss
      {:error, reason} -> {:error, {:metadata_read, reason}}
    end
  end

  @doc false
  # Whether the entry file at `path` reads but its metadata doesn't decode.
  def undecodable?(path), do: match?({:error, {:invalid_metadata, _reason}}, read_metadata(path))

  @doc false
  # Of several entry files in `dir` for one key, as a crash between
  # publishing a replacement and deleting the old file leaves, the one whose
  # metadata was created last. Files whose metadata doesn't decode come
  # first, so they lose to any that does.
  def newest(dir, filenames) do
    Enum.max_by(filenames, fn filename ->
      case read_metadata(Path.join(dir, filename)) do
        {:ok, %{created_at: created_at}} -> {1, created_at_us(created_at), filename}
        _undecodable -> {0, 0, filename}
      end
    end)
  end

  defp created_at_us(created_at) when is_binary(created_at) do
    case DateTime.from_iso8601(created_at) do
      {:ok, datetime, _offset} -> DateTime.to_unix(datetime, :microsecond)
      {:error, _reason} -> 0
    end
  end

  defp created_at_us(_created_at), do: 0

  @doc false
  # The names of `hash`'s entry files in `dir`.
  def entry_filenames(dir, hash) do
    prefix = hash <> "."

    case RawFile.list_dir(dir) do
      {:ok, names} ->
        for name <- names,
            String.starts_with?(name, prefix),
            match?({:entry, _hash, _row}, classify(name)),
            do: name

      {:error, _reason} ->
        []
    end
  end

  defp encode_metadata(state, body_sha256) do
    state.metadata
    |> Map.merge(%{
      metadata_version: @metadata_version,
      body_byte_size: state.size,
      body_sha256: body_sha256
    })
    |> :erlang.term_to_binary([:deterministic])
  end

  defp decode_metadata(binary, descriptor) do
    metadata = safe_term(binary)

    case validate_metadata(metadata, descriptor) do
      {:ok, metadata} -> {:ok, metadata}
      {:error, reason} -> handle_invalid_metadata(reason)
    end
  rescue
    ArgumentError -> handle_invalid_metadata(:decode_failed)
  end

  # Stored metadata names atoms from ImagePipe's own modules, the URL
  # builder's, and libvips enums. A VM that loads code lazily (mix run, IEx)
  # may not have created them yet when it reads entries an earlier VM wrote,
  # so a refused decode loads those modules and tries once more.
  defp safe_term(binary) do
    :erlang.binary_to_term(binary, [:safe])
  rescue
    ArgumentError ->
      [:image_pipe, :image_pipe_url, :vix]
      |> Enum.flat_map(&Application.spec(&1, :modules))
      |> :code.ensure_modules_loaded()

      :erlang.binary_to_term(binary, [:safe])
  end

  # The metadata must describe the body its file's name does.
  defp validate_metadata(
         %{
           metadata_version: @metadata_version,
           body_byte_size: size,
           body_sha256: sha,
           cost_us: cost
         } = metadata,
         %{size_bytes: size, body_sha256: sha, cost_us: cost}
       ),
       do: {:ok, metadata}

  defp validate_metadata(%{metadata_version: @metadata_version}, _descriptor),
    do: {:error, :invalid_filename}

  defp validate_metadata(%{metadata_version: _other}, _descriptor),
    do: {:error, :version_mismatch}

  defp validate_metadata(_metadata, _descriptor), do: {:error, :invalid_shape}

  defp handle_invalid_metadata(reason), do: {:error, {:invalid_metadata, reason}}

  defp cost_us(metadata), do: Map.get(metadata, :cost_us, 0)

  defp finalize_body_sha256(hash_context) do
    hash_context
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp cleanup_sink_state(%{io: io} = state) do
    _result = :file.close(io)
    cleanup_sink_state(Map.delete(state, :io))
  end

  # Best effort: the sweep removes a temp file that can't be deleted now.
  defp cleanup_sink_state(state) do
    _result = RawFile.delete(state.temp_path)
    :ok
  end

  @doc false
  def paths(%Key{hash: hash}, opts), do: paths_from_hash(hash, opts)

  @doc false
  # The options were validated with the cache configuration.
  def paths_from_hash(hash, opts) when is_binary(hash) and is_list(opts) do
    root = Keyword.fetch!(opts, :root)

    with {:ok, partition} <- partition(hash) do
      dir = Path.join(root, partition)

      with :ok <- checked_partition(root, dir) do
        {:ok, %{root: root, dir: dir, hash: hash}}
      end
    end
  end

  @doc false
  def delete_victims([], _opts), do: :ok

  def delete_victims(victims, opts) do
    Enum.each(victims, fn victim ->
      with {:ok, victim_paths} <- paths_from_hash(victim.key_hash, opts) do
        rm_tolerant(Path.join(victim_paths.dir, victim.filename))
      end
    end)
  end

  defp rm_tolerant(path) do
    case RawFile.delete(path) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        log_delete_failure(reason)
    end
  end

  # Path omitted: entry filenames embed the cache key hash (a cache-adapter
  # internal). Log the reason only.
  defp log_delete_failure(reason) do
    require Logger
    Logger.warning("cache: victim delete failed: reason=#{inspect(reason)}")
    :ok
  end

  # One directory level, named for the hash's first byte: 256 directories
  # whatever the number of entries, since each directory takes an inode and
  # a block that the cap doesn't count.
  defp partition(hash) do
    if hex64?(hash, :any),
      do: {:ok, binary_part(hash, 0, 2)},
      else: {:error, {:invalid_hash, hash}}
  end

  defp checked_partition(root, dir) do
    case CheckedDirs.checked?(dir) do
      true ->
        :ok

      false ->
        with :ok <- validate_under_root(root, dir), do: CheckedDirs.put(dir)
    end
  end

  defp validate_under_root(root, path) do
    root = Path.expand(root)
    path = Path.expand(path)
    relative = Path.relative_to(path, root, force: true)

    # Symlinks resolve against root. A plain prefix check would allow a
    # partition directory symlink to point outside the cache root.
    case SafePath.relative(relative, root) do
      {:ok, _relative} -> :ok
      :error -> {:error, {:path_outside_root, path}}
    end
  end

  @doc false
  def metadata_version, do: @metadata_version

  @doc false
  # An entry's filename carries what Admission needs to count and score it,
  # so its startup scan lists names instead of reading metadata: the body's
  # size and digest, the render cost, and the length of the metadata after
  # the body.
  def entry_filename(hash, body_sha256, size, cost, meta),
    do: "#{hash}.#{body_sha256}.#{size}.#{cost}.#{meta}.entry"

  @doc false
  def parse_filename(filename) do
    case entry_parts(filename) do
      {:ok, hash, body_sha256, {_raw_hash, size, cost, _raw_sha256, meta}} ->
        {:ok,
         %{
           key_hash: hash,
           body_sha256: body_sha256,
           size_bytes: size,
           cost_us: cost,
           meta_bytes: meta,
           filename: filename
         }}

      :error ->
        {:error, :invalid_filename}
    end
  end

  @doc false
  # The row Admission keeps for an entry: `{key hash, size, cost, body
  # SHA-256, metadata length}`, with both hashes as raw 32-byte binaries.
  def entry_row(filename) do
    case entry_parts(filename) do
      {:ok, _hash, _body_sha256, row} -> {:ok, row}
      :error -> :error
    end
  end

  @doc false
  # What a file in a partition directory is, by its name: an entry with its
  # key hash and row, a temp file, a file of the two-file layout ImagePipe
  # stored before (a `.meta`, or a `.body` with or without size and cost),
  # or none of these.
  def classify(<<?., hash::binary-size(64), ?., rest::binary>>) do
    if hex64?(hash, :lower) and temp_suffix?(rest), do: :temp, else: :unrelated
  end

  def classify(<<hash::binary-size(64), ".meta">>) do
    if hex64?(hash, :lower), do: :legacy, else: :unrelated
  end

  def classify(<<hash::binary-size(64), ?., rest::binary>> = name) do
    case entry_parts(name) do
      {:ok, hash, _body_sha256, row} ->
        {:entry, hash, row}

      :error ->
        if hex64?(hash, :lower) and String.ends_with?(rest, ".body"),
          do: :legacy,
          else: :unrelated
    end
  end

  def classify(_name), do: :unrelated

  # The hashes are matched by position, and decoding them checks they are
  # lowercase hex.
  defp entry_parts(<<hash::binary-size(64), ?., body_sha256::binary-size(64), ?., rest::binary>>) do
    with {:ok, raw_hash} <- Base.decode16(hash, case: :lower),
         {:ok, raw_sha256} <- Base.decode16(body_sha256, case: :lower),
         {size, <<?., rest::binary>>} <- digits(rest),
         {cost, <<?., rest::binary>>} <- digits(rest),
         {meta, ".entry"} when meta > 0 <- digits(rest) do
      {:ok, hash, body_sha256, {raw_hash, size, cost, raw_sha256, meta}}
    else
      _invalid -> :error
    end
  end

  defp entry_parts(_name), do: :error

  # Digits only: a sign would let a planted name count negative bytes.
  defp digits(<<digit, rest::binary>>) when digit in ?0..?9, do: digits(rest, digit - ?0)
  defp digits(_string), do: :error

  defp digits(<<digit, rest::binary>>, integer) when digit in ?0..?9,
    do: digits(rest, integer * 10 + digit - ?0)

  defp digits(rest, integer), do: {integer, rest}

  # The random part temp_path/1 writes: URL-safe Base64.
  defp temp_suffix?(<<".tmp">>), do: false
  defp temp_suffix?(rest), do: temp_random?(rest)

  defp temp_random?(<<".tmp">>), do: true

  defp temp_random?(<<char, rest::binary>>)
       when char in ?a..?z or char in ?A..?Z or char in ?0..?9 or char in [?_, ?-],
       do: temp_random?(rest)

  defp temp_random?(_rest), do: false

  # Creates the partition directory only when `fun` finds it missing, so a
  # write into an existing partition makes no directory calls.
  defp in_partition(paths, fun) do
    case fun.() do
      {:error, :enoent} ->
        with :ok <- RawFile.make_dir_p(paths.dir), do: fun.()

      result ->
        result
    end
  end

  defp temp_path(paths) do
    random = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    Path.join(paths.dir, ".#{paths.hash}.#{random}.tmp")
  end

  # 64 hex digits, scanned because OTP 28 and later rebuild a regex at every
  # use. Body digests are lowercase.
  defp hex64?(string, letters) when byte_size(string) == 64, do: hex?(string, letters)
  defp hex64?(_string, _letters), do: false

  defp hex?(<<>>, _letters), do: true

  defp hex?(<<char, rest::binary>>, letters) do
    (char in ?0..?9 or char in ?a..?f or (letters == :any and char in ?A..?F)) and
      hex?(rest, letters)
  end
end
