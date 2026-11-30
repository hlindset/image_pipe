defmodule ImagePipe.Cache.FileSystem.SweepTest do
  use ExUnit.Case, async: true

  alias ImagePipe.Cache.FileSystem
  alias ImagePipe.Cache.FileSystem.Store
  alias ImagePipe.Cache.FileSystem.Sweep
  alias ImagePipe.Test.CacheEntries
  alias ImagePipe.Test.Caches

  @hash String.duplicate("a", 64)
  @other String.duplicate("b", 64)
  @sha String.duplicate("c", 64)
  @old System.os_time(:second) - 7_200

  setup do
    root = Path.join(System.tmp_dir!(), "image_pipe_sweep_#{System.unique_integer([:positive])}")
    dir = Path.join([root, "aa"])
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, root: root, dir: dir}
  end

  defp write!(dir, name, mtime \\ nil) do
    path = Path.join(dir, name)
    File.write!(path, "bytes")
    if mtime, do: File.touch!(path, mtime)
    path
  end

  test "removes expired temps and keeps everything live", %{root: root, dir: dir} do
    live = CacheEntries.age!(CacheEntries.write!(root, @hash, "body", %{}))
    staged_name = write!(dir, ".image-pipe-Ab_c-dE.tmp", @old)
    expired_temp = write!(dir, ".#{@hash}.Ab_c-dE.tmp", @old)
    fresh_temp = write!(dir, ".#{@other}.Ab_c-dE.tmp")
    unrelated = write!(dir, "notes.txt", @old)

    assert %{temps: 1, replaced: 0, bytes: 5, removed: []} = Sweep.sweep_root(root)

    refute File.exists?(expired_temp)

    for path <- [live, staged_name, fresh_temp, unrelated],
        do: assert(File.exists?(path))
  end

  # A crash between publishing a replacement and deleting the old file
  # leaves two files for one key. The one created last is the entry.
  test "removes an old entry file that a newer one for its key replaced", %{root: root} do
    {key, paths} = entry!(root, "a")
    current = CacheEntries.file!([root: root], key.hash)
    CacheEntries.age!(current)
    stranded = CacheEntries.age!(plant_copy!(root, current, "older", "2026-10-08T10:00:00Z"))
    fresh = plant_copy!(root, current, "fresh older", "2026-10-07T10:00:00Z")

    assert %{replaced: 1, removed: removed} = Sweep.sweep_root(root)

    assert removed == [{key.hash, Path.basename(stranded)}]
    refute File.exists?(stranded)
    assert File.exists?(current)
    assert File.exists?(fresh)
    assert Path.dirname(current) == paths.dir
    assert {:hit, entry} = FileSystem.get(key, root: root, max_size_bytes: 1_000_000)
    assert entry.body == "body a"
  end

  test "keeps the newest of a key's files even when it isn't the one written last", %{root: root} do
    {key, _paths} = entry!(root, "b")
    older = CacheEntries.age!(CacheEntries.file!([root: root], key.hash))
    newer = CacheEntries.age!(plant_copy!(root, older, "newer", "2026-10-10T10:00:00Z"))

    assert %{replaced: 1, removed: [{_hash, removed}]} = Sweep.sweep_root(root)

    assert removed == Path.basename(older)
    assert File.exists?(newer)
  end

  # A copy of the entry file at `path` with another body and creation time.
  defp plant_copy!(root, path, body, created_at) do
    {_body, metadata} = CacheEntries.read!(path)
    hash = path |> Path.basename() |> binary_part(0, 64)

    metadata =
      metadata
      |> Map.drop([:body_byte_size, :body_sha256, :cost_us])
      |> Map.put(:created_at, created_at)

    CacheEntries.write!(root, hash, body, metadata)
  end

  test "removes old entry files whose metadata the cache can't read", %{root: root} do
    {readable_key, _paths} = entry!(root, "1")
    {unreadable_key, _paths} = entry!(root, "2")
    readable = CacheEntries.file!([root: root], readable_key.hash)
    unreadable = CacheEntries.file!([root: root], unreadable_key.hash)
    CacheEntries.corrupt_metadata!(unreadable)
    unmark!(root)
    CacheEntries.age!(readable)
    CacheEntries.age!(unreadable)

    assert %{unreadable: 1, replaced: 0, removed: removed} = Sweep.sweep_root(root)

    assert removed == [{unreadable_key.hash, Path.basename(unreadable)}]
    refute File.exists?(unreadable)
    assert {:hit, _entry} = FileSystem.get(readable_key, root: root, max_size_bytes: 1_000_000)
  end

  describe "metadata version marker" do
    setup %{root: root} do
      {key, _paths} = entry!(root, "6")
      path = CacheEntries.file!([root: root], key.hash)
      CacheEntries.corrupt_metadata!(path)
      CacheEntries.age!(path)
      unmark!(root)
      %{path: path, marker: Path.join(root, ".metadata-version")}
    end

    test "a cache swept at this version skips the decode check", ctx do
      File.write!(ctx.marker, current_version())

      assert %{unreadable: 0} = Sweep.sweep_root(ctx.root)
      assert File.exists?(ctx.path)
    end

    test "a cache without a marker is checked once, then marked", ctx do
      assert %{unreadable: 1} = Sweep.sweep_root(ctx.root)
      refute File.exists?(ctx.path)
      assert File.read!(ctx.marker) == current_version()
    end

    test "metadata too new to remove keeps the cache unmarked until it goes", ctx do
      File.touch!(ctx.path)

      assert %{unreadable: 0} = Sweep.sweep_root(ctx.root)
      assert File.exists?(ctx.path)
      refute File.exists?(ctx.marker)

      CacheEntries.age!(ctx.path)
      assert %{unreadable: 1} = Sweep.sweep_root(ctx.root)
      assert File.read!(ctx.marker) == current_version()
    end

    test "a cache swept at another version is checked again", ctx do
      File.write!(ctx.marker, "1")

      assert %{unreadable: 1} = Sweep.sweep_root(ctx.root)
      refute File.exists?(ctx.path)
      assert File.read!(ctx.marker) == current_version()
    end
  end

  defp current_version, do: Integer.to_string(Store.metadata_version())

  # Writing an entry starts a cache on the root, whose startup sweep marks it
  # as checked. Metadata that stops decoding afterwards models a cache last
  # swept at another version.
  defp unmark!(root), do: File.rm!(Path.join(root, ".metadata-version"))

  test "keeps an entry file it can't read for now, such as on a permission error", %{
    root: root
  } do
    {key, _paths} = entry!(root, "4")
    path = CacheEntries.age!(CacheEntries.file!([root: root], key.hash))
    unmark!(root)
    File.chmod!(path, 0o000)
    on_exit(fn -> File.chmod(path, 0o644) end)

    assert %{unreadable: 0, replaced: 0} = Sweep.sweep_root(root)

    File.chmod!(path, 0o644)
    assert {:hit, _entry} = FileSystem.get(key, root: root, max_size_bytes: 1_000_000)
  end

  defp entry!(root, digit) do
    key = %ImagePipe.Cache.Key{hash: String.duplicate(digit, 64), data: [entry: digit]}

    metadata =
      struct!(ImagePipe.Cache.Entry.Metadata,
        content_type: "image/webp",
        headers: [],
        created_at: ~U[2026-10-09 10:00:00Z],
        output_format: :webp
      )

    {key, Caches.write!([root: root], key, metadata, "body " <> digit)}
  end

  test "skips directories that aren't cache partitions", %{root: root} do
    state = Path.join(root, ".cache_state")
    File.mkdir_p!(state)
    path = write!(state, ".#{@hash}.Ab_c-dE.tmp", @old)

    assert %{temps: 0} = Sweep.sweep_root(root)
    assert File.exists?(path)
  end

  # Entries used to sit two directory levels down, as `aa/bb/<hash>.meta`,
  # and then in a `.meta` and a `.body` file. No read or count finds them,
  # so they're deleted whatever their age.
  test "removes files of the earlier layouts whatever their age", %{root: root, dir: dir} do
    nested = Path.join(dir, "bb")
    File.mkdir_p!(nested)
    write!(nested, "#{@hash}.meta")
    write!(nested, "#{@hash}.#{@sha}.5.0.body")
    write!(nested, ".#{@hash}.Ab_c-dE.tmp")
    meta = write!(dir, "#{@other}.meta")
    body = write!(dir, "#{@other}.#{@sha}.5.0.body")
    digest_body = write!(dir, "#{@other}.#{@sha}.body")
    current = CacheEntries.write!(root, @hash, "body", %{})

    assert %{legacy: 6, bytes: 30, removed: []} = Sweep.sweep_root(root)

    refute File.exists?(nested)
    for path <- [meta, body, digest_body], do: refute(File.exists?(path))
    assert File.exists?(current)
  end

  test "a missing root is an empty sweep" do
    assert %{temps: 0, replaced: 0, unreadable: 0, legacy: 0, bytes: 0} =
             Sweep.sweep_root(Path.join(System.tmp_dir!(), "missing-#{System.unique_integer()}"))
  end
end
