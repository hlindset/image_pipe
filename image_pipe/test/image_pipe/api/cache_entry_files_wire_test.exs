defmodule ImagePipe.API.CacheEntryFilesWireTest do
  # Each cache entry is one file, named for its key, body digest, size, cost,
  # and metadata length, holding the body followed by the metadata.
  use ExUnit.Case, async: true

  import Plug.Test

  alias ImagePipe.Cache.FileSystem.Admission
  alias ImagePipe.Cache.FileSystem.Store
  alias ImagePipe.Test.CacheEntries
  alias ImagePipe.Test.Caches

  @small "/w=12/format=png/src/beach.jpg"
  @large "/w=20/format=png/src/beach.jpg"

  setup ctx do
    root =
      Path.join(System.tmp_dir!(), "image-pipe-entry-files-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(root) end)
    sources = Path.join(root, "sources")
    File.mkdir_p!(sources)
    File.cp!("priv/static/images/beach.jpg", Path.join(sources, "beach.jpg"))
    cache_root = Path.join(root, "output")

    opts = [
      sources: [
        path: [
          adapter: ImagePipe.Source.File,
          match: :path,
          options: [root: sources, root_id: "entry-files"]
        ]
      ],
      cache: [
        root: cache_root,
        max_size_bytes: 50_000_000,
        max_remembered_bytes: Map.get(ctx, :max_remembered_bytes, 64 * 1024 * 1024)
      ]
    ]

    %{opts: start!(opts), cache_root: cache_root}
  end

  test "a write stores the body and its metadata in one file", ctx do
    first = request(@small, ctx.opts)
    assert first.status == 200

    assert [path] = CacheEntries.files(ctx.cache_root)
    assert Path.wildcard(Path.join(ctx.cache_root, "**/*.{meta,body}")) == []

    {body, metadata} = CacheEntries.read!(path)
    assert body == first.resp_body
    assert metadata.body_byte_size == byte_size(body)
    assert metadata.content_type == "image/png"
  end

  test "a hit read from disk sends the body without the metadata after it", ctx do
    first = request(@small, ctx.opts)

    # The write forgot the entry's memory, so this hit reads the file.
    cold = request(@small, ctx.opts)
    assert cold.status == 200
    assert cold.resp_body == first.resp_body
  end

  test "a hit after a restart finds the entry from the startup scan", ctx do
    first = request(@small, ctx.opts)
    opts = restart!(ctx.opts)

    again = request(@small, opts)
    assert again.status == 200
    assert again.resp_body == first.resp_body
    assert %{output: %{hits: 1, entries: 1}} = ImagePipe.cache_stats(Caches.instance(opts))
  end

  @tag max_remembered_bytes: 0
  test "a remembered hit sends the body by path and stops before the metadata", ctx do
    first = request(@small, ctx.opts)
    _disk = request(@small, ctx.opts)

    remembered = request(@small, ctx.opts)
    assert remembered.status == 200
    assert remembered.resp_body == first.resp_body

    [path] = CacheEntries.files(ctx.cache_root)
    File.rm!(path)

    again = request(@small, ctx.opts)
    assert again.resp_body == first.resp_body
    assert [_path] = CacheEntries.files(ctx.cache_root)
  end

  test "a replacement that a crash left beside the old file wins at startup", ctx do
    small = request(@small, ctx.opts)
    large = request(@large, ctx.opts)
    [small_path, large_path] = paths_by_body(ctx.cache_root, [small, large])
    {_body, small_metadata} = CacheEntries.read!(small_path)
    {large_body, large_metadata} = CacheEntries.read!(large_path)
    hash = hash(small_path)

    # As if a replacement of the small entry was published and the node died
    # before deleting the old file.
    newer =
      CacheEntries.write!(
        ctx.cache_root,
        hash,
        large_body,
        Map.put(large_metadata, :created_at, later(small_metadata.created_at))
      )

    Enum.each([small_path, newer], &CacheEntries.age!/1)
    opts = restart!(ctx.opts)

    assert request(@small, opts).resp_body == large.resp_body
    refute File.exists?(small_path)
    assert File.exists?(newer)
    assert %{output: %{entries: 2}} = ImagePipe.cache_stats(Caches.instance(opts))
  end

  test "the startup scan deletes the files of earlier layouts and stale temp files", ctx do
    _first = request(@small, ctx.opts)
    [kept] = CacheEntries.files(ctx.cache_root)
    dir = Path.dirname(kept)
    hash = String.duplicate("b", 64)
    sha = String.duplicate("c", 64)

    meta = plant!(Path.join(dir, hash <> ".meta"), "metadata")
    body = plant!(Path.join(dir, "#{hash}.#{sha}.4.0.body"), "body")
    two_level = plant!(Path.join([ctx.cache_root, "bb", "bb", hash <> ".meta"]), "metadata")
    stale = dir |> Path.join(".#{hash}.abc.tmp") |> plant!("partial") |> CacheEntries.age!()
    fresh = plant!(Path.join(dir, ".#{hash}.def.tmp"), "partial")

    restart!(ctx.opts)

    for path <- [meta, body, two_level, stale], do: refute(File.exists?(path))
    assert File.exists?(fresh)
    assert File.exists?(kept)
  end

  test "after a metadata version change the scan deletes entries it can't decode", ctx do
    _first = request(@small, ctx.opts)
    [kept] = CacheEntries.files(ctx.cache_root)
    hash = String.duplicate("d", 64)

    undecodable =
      ctx.cache_root
      |> CacheEntries.write!(hash, "body", %{metadata_version: Store.metadata_version() - 1})
      |> CacheEntries.age!()

    File.rm!(Path.join(ctx.cache_root, ".metadata-version"))
    opts = restart!(ctx.opts)

    refute File.exists?(undecodable)
    assert File.exists?(kept)
    assert %{output: %{entries: 1}} = ImagePipe.cache_stats(Caches.instance(opts))
  end

  defp start!(opts) do
    opts = Caches.start!(opts)
    root = opts[:cache][:root]
    [{pid, _value}] = Registry.lookup(Store.registry_name(root), root)
    :ok = Admission.await_scan(pid)
    opts
  end

  defp restart!(opts) do
    :ok = ExUnit.Callbacks.stop_supervised(Caches.instance(opts))
    start!(opts)
  end

  defp request(path, opts) do
    response = ImagePipe.Plug.call(conn(:get, path), Caches.plug(opts))
    Caches.await_writes(opts)
    response
  end

  defp paths_by_body(root, responses) do
    files = CacheEntries.files(root)

    for response <- responses do
      Enum.find(files, fn path -> elem(CacheEntries.read!(path), 0) == response.resp_body end)
    end
  end

  defp hash(path), do: path |> Path.basename() |> binary_part(0, 64)

  defp later(created_at) do
    {:ok, datetime, 0} = DateTime.from_iso8601(created_at)
    datetime |> DateTime.add(60) |> DateTime.to_iso8601()
  end

  defp plant!(path, contents) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
    path
  end
end
