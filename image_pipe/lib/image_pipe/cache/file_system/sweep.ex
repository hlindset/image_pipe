defmodule ImagePipe.Cache.FileSystem.Sweep do
  # Removes files a VM that died left behind: temp files whose owner is gone,
  # and an entry file a newer one for the same key replaced, as a crash
  # between publishing the replacement and deleting the old file leaves. It
  # also removes entry files whose metadata the cache can't decode, such as
  # ones another ImagePipe version wrote. That check reads every entry's
  # metadata, so it runs only when `.metadata-version` at the root is
  # missing or names another version than `Store.metadata_version/0`. A
  # sweep that ran it and left no metadata it can't decode writes the
  # current version there. An entry file it can't read, as on a permission
  # or I/O error, stays. A sweep returns the entries it removed, so Admission
  # stops counting them. A file counts only once it is older than the grace
  # period, so the sweep leaves alone what this node's requests are still
  # writing. No request holds a temp file for anywhere near an hour.
  #
  # Files of the layouts ImagePipe used before go whatever their age, since
  # nothing reads or counts them: entries two directory levels down, and the
  # `.meta` and `.body` files of entries stored as two files.
  @moduledoc false

  alias ImagePipe.Cache.FileSystem.Store
  alias ImagePipe.RawFile
  alias ImagePipe.Telemetry

  @grace_ms 3_600_000
  @marker ".metadata-version"
  @counts %{
    temps: 0,
    replaced: 0,
    unreadable: 0,
    legacy: 0,
    bytes: 0,
    removed: [],
    pending?: false
  }

  @doc false
  # Sweeps the cache at `root` and tells its Admission, found in `registry`,
  # what it removed.
  def run(root, pool, telemetry_opts, registry) do
    removed = scan(root, pool, telemetry_opts, fn _partition, _names -> :ok end)

    case Registry.lookup(registry, root) do
      [{admission, _value}] -> GenServer.cast(admission, {:swept, removed})
      [] -> :ok
    end
  end

  @doc false
  # Sweeps the cache at `root` and returns the removed entries, as
  # `{key_hash, filename}`. Calls `on_partition` with each partition
  # directory once it is swept, and its names as `{name,
  # Store.classify(name)}`, from the task that listed it, so a caller that
  # counts the entries doesn't list the tree again. The names leave out the
  # files the sweep removed.
  def scan(root, pool, telemetry_opts, on_partition) do
    Telemetry.span(telemetry_opts, [:cache, :sweep], %{pool: pool}, fn ->
      {removed, counts} = Map.pop(sweep_root(root, on_partition), :removed)
      {removed, Map.put(counts, :result, :ok)}
    end)
  end

  @doc false
  # Each partition is swept in its own task, so the names it lists are
  # collected with that task rather than all in one heap.
  def sweep_root(root, on_partition \\ fn _partition, _names -> :ok end) do
    cutoff = cutoff()
    check_decode? = marked_version(root) != Store.metadata_version()

    {pending?, counts} =
      root
      |> partitions()
      |> Task.async_stream(&sweep_partition(&1, cutoff, check_decode?, on_partition),
        max_concurrency: System.schedulers_online(),
        ordered: false,
        timeout: :infinity
      )
      |> Enum.reduce(@counts, fn {:ok, partition}, counts -> merge(counts, partition) end)
      |> Map.pop(:pending?)

    if check_decode? and not pending?, do: mark_version(root)
    counts
  end

  defp sweep_partition(partition, cutoff, check_decode?, on_partition) do
    {names, counts} = remove_legacy(partition, list(partition), @counts)

    {names, counts} =
      if check_decode?,
        do: remove_unreadable(partition, names, cutoff, counts),
        else: {names, counts}

    {classified, counts} =
      names
      |> Enum.map(&{&1, Store.classify(&1)})
      |> sweep_names(partition, cutoff, counts)

    on_partition.(partition, classified)
    counts
  end

  # Entries used to sit a second directory level down, and then in a
  # `.meta` and a `.body` file, where nothing reads or counts them, so their
  # files go whatever their age. A partition's own files never have a
  # two-character name.
  defp remove_legacy(partition, names, counts) do
    Enum.reduce(names, {[], counts}, fn
      <<a, b>>, {kept, counts}
      when (a in ?0..?9 or a in ?a..?f) and (b in ?0..?9 or b in ?a..?f) ->
        {kept, remove_dir(Path.join(partition, <<a, b>>), counts)}

      name, {kept, counts} ->
        if Store.classify(name) == :legacy,
          do: {kept, remove(Path.join(partition, name), :legacy, counts)},
          else: {[name | kept], counts}
    end)
  end

  defp remove_dir(dir, counts) do
    counts =
      dir
      |> list()
      |> Enum.reduce(counts, &remove(Path.join(dir, &1), :legacy, &2))

    _ = RawFile.delete_dir(dir)
    counts
  end

  defp merge(counts, group) do
    Map.merge(counts, group, fn
      :removed, removed, more -> more ++ removed
      :pending?, pending?, more -> pending? or more
      _count, count, more -> count + more
    end)
  end

  defp marked_version(root) do
    with {:ok, contents} <- RawFile.read(Path.join(root, @marker)),
         {version, ""} <- Integer.parse(contents) do
      version
    else
      _missing_or_invalid -> nil
    end
  end

  # Written under a fixed second name and renamed, so a crash leaves the old
  # marker or none, and the next write replaces what it left. A marker that
  # can't be written only means the next sweep checks every entry's metadata
  # again.
  defp mark_version(root) do
    marker = Path.join(root, @marker)
    temp = marker <> ".new"

    with :ok <- RawFile.write(temp, Integer.to_string(Store.metadata_version())),
         do: RawFile.rename(temp, marker)
  end

  # Returns the names still present. An entry whose metadata won't decode
  # and is too new to remove sets `pending?`, which keeps the version
  # unmarked so the next sweep checks again. The age check runs after the
  # read, since a rewrite moves the mtime.
  defp remove_unreadable(dir, names, cutoff, counts) do
    Enum.reduce(names, {[], counts}, fn name, {kept, counts} ->
      path = Path.join(dir, name)

      cond do
        not String.ends_with?(name, ".entry") or not Store.undecodable?(path) ->
          {[name | kept], counts}

        older?(path, cutoff) ->
          {kept, remove(path, :unreadable, counts)}

        true ->
          {[name | kept], %{counts | pending?: true}}
      end
    end)
  end

  # The partition directories directly under `dir`, matched by name. A
  # non-directory with a partition name lists as empty.
  defp partitions(dir) do
    for <<a, b>> = name <- list(dir), hex?(a) and hex?(b), do: Path.join(dir, name)
  end

  defp hex?(char), do: char in ?0..?9 or char in ?a..?f

  defp cutoff, do: System.os_time(:millisecond) - @grace_ms

  defp list(dir) do
    case RawFile.list_dir(dir) do
      {:ok, names} -> names
      {:error, _reason} -> []
    end
  end

  # Removes stale temp files, and of a key's several entry files, those the
  # newest replaced. A replace publishes its file before it deletes the old
  # one, so a key has two only for a moment unless a crash came between.
  # Returns the names still present.
  defp sweep_names(classified, dir, cutoff, counts) do
    entries =
      Enum.group_by(
        for({name, {:entry, hash, _row}} <- classified, do: {hash, name}),
        &elem(&1, 0),
        &elem(&1, 1)
      )

    removed =
      for {_hash, [_first, _second | _more] = names} <- entries,
          newest = Store.newest(dir, names),
          name <- names,
          name != newest,
          older?(Path.join(dir, name), cutoff),
          do: name

    counts = Enum.reduce(removed, counts, &remove(Path.join(dir, &1), :replaced, &2))

    Enum.flat_map_reduce(classified, counts, fn
      {name, :temp} = named, counts ->
        path = Path.join(dir, name)

        if older?(path, cutoff),
          do: {[], remove(path, :temps, counts)},
          else: {[named], counts}

      {name, _kind} = named, counts ->
        if name in removed, do: {[], counts}, else: {[named], counts}
    end)
  end

  defp older?(path, cutoff) do
    case RawFile.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} -> mtime * 1000 < cutoff
      {:error, _reason} -> false
    end
  end

  defp remove(path, kind, counts) do
    with {:ok, %{size: size}} <- RawFile.stat(path),
         :ok <- RawFile.delete(path) do
      counts
      |> Map.update!(kind, &(&1 + 1))
      |> Map.update!(:bytes, &(&1 + size))
      |> removed(kind, Path.basename(path))
    else
      _gone_or_failed -> counts
    end
  end

  # An entry file names its key, which Admission stops counting if the file
  # is the one it counts.
  defp removed(counts, kind, name) when kind in [:unreadable, :replaced] do
    case Store.classify(name) do
      {:entry, hash, _row} -> Map.update!(counts, :removed, &[{hash, name} | &1])
      _other -> counts
    end
  end

  defp removed(counts, _kind, _name), do: counts
end
