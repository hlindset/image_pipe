defmodule ImagePipe.API.TransientWireTest do
  # A `transient` response is served like any other, but isn't written to the
  # output cache. It still reads an entry another request stored.
  use ExUnit.Case, async: true

  import Plug.Test

  alias ImagePipe.Test.CacheEntries
  alias ImagePipe.Test.CacheObserver
  alias ImagePipe.Test.Caches

  @image "w=12/format=png"

  setup context do
    sources =
      Path.join(System.tmp_dir!(), "image-pipe-transient-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(sources) end)
    File.mkdir_p!(sources)
    File.cp!("priv/static/images/beach.jpg", Path.join(sources, "beach.jpg"))

    opts =
      CacheObserver.observe(
        [
          sources: [
            path: [
              adapter: ImagePipe.Source.File,
              match: :path,
              options: [root: sources, root_id: "transient"]
            ]
          ]
        ] ++ Map.get(context, :config, [])
      )

    %{opts: opts, cache_root: opts[:cache][:root]}
  end

  test "a transient miss is served and leaves the cache empty", ctx do
    for options <- [@image, "w=12/output=blurhash", "output=info"] do
      stored = stored_files(ctx.cache_root)
      transient = request("#{options}/transient", ctx.opts)
      assert transient.status == 200
      assert_received {:cache_lookup, :response, _hash}

      assert stored_files(ctx.cache_root) == stored
      refute_received {:cache_put, _hash, _body}
      refute_received {:cache_abort, _hash}
      refute_received {:cache_write_error, _hash}

      normal = request(options, ctx.opts)
      assert normal.resp_body == transient.resp_body
      assert_received {:cache_put, _hash, _body}
    end

    assert %{output: %{entries: 3, hits: 0, misses: 6}} =
             ImagePipe.cache_stats(Caches.instance(ctx.opts))
  end

  test "a transient request is served the entry a normal request stored", ctx do
    normal = request(@image, ctx.opts)
    assert_received {:cache_put, _hash, _body}

    transient = request("#{@image}/transient/debug", ctx.opts)
    assert transient.status == 200
    assert transient.resp_body == normal.resp_body
    assert Plug.Conn.get_resp_header(transient, "x-imagepipe-cache") == ["hit"]
    refute_received {:cache_put, _hash, _body}

    assert %{output: %{entries: 1, hits: 1, misses: 1}} =
             ImagePipe.cache_stats(Caches.instance(ctx.opts))
  end

  test "a normal request after a transient one misses, then stores", ctx do
    transient = request("#{@image}/transient", ctx.opts)
    assert stored_files(ctx.cache_root) == []

    normal = request("#{@image}/debug", ctx.opts)
    assert Plug.Conn.get_resp_header(normal, "x-imagepipe-cache") == ["miss"]
    assert normal.resp_body == transient.resp_body
    assert [_entry] = CacheEntries.files(ctx.cache_root)

    again = request("#{@image}/transient/debug", ctx.opts)
    assert Plug.Conn.get_resp_header(again, "x-imagepipe-cache") == ["hit"]
  end

  test "a transient miss with debug headers names no stored entry", ctx do
    transient = request("#{@image}/transient/debug", ctx.opts)
    assert Plug.Conn.get_resp_header(transient, "x-imagepipe-cache") == ["miss"]
    assert Plug.Conn.get_resp_header(transient, "x-imagepipe-cache-key") == []
  end

  test "transient changes no response header, and shares the ETag", ctx do
    transient = request("#{@image}/transient", ctx.opts)
    normal = request(@image, ctx.opts)
    hit = request("#{@image}/transient", ctx.opts)

    assert [etag] = Plug.Conn.get_resp_header(normal, "etag")
    assert headers(transient) == headers(normal)
    assert headers(hit) == headers(normal)

    not_modified = request("#{@image}/transient", ctx.opts, [{"if-none-match", etag}])
    assert not_modified.status == 304
  end

  @tag config: [presets: %{"once" => "transient"}]
  test "transient=false turns off a preset's transient", ctx do
    preset = request("#{@image}/preset=once", ctx.opts)
    assert preset.status == 200
    assert stored_files(ctx.cache_root) == []

    stored = request("#{@image}/preset=once/transient=false", ctx.opts)
    assert stored.resp_body == preset.resp_body
    assert [_entry] = CacheEntries.files(ctx.cache_root)
  end

  test "in-process processing doesn't store a transient result", ctx do
    instance = Caches.instance(ctx.opts)

    builder = fn options ->
      ImagePipe.URL.new(options)
      |> ImagePipe.URL.group(resize: [width: 12])
      |> ImagePipe.URL.output(format: :png)
    end

    assert {:ok, _result} =
             ImagePipe.run(instance, builder.(transient: true), {:source, "beach.jpg"})

    Caches.await_writes(ctx.opts)
    assert stored_files(ctx.cache_root) == []

    assert {:ok, _result} = ImagePipe.run(instance, builder.([]), {:source, "beach.jpg"})
    Caches.await_writes(ctx.opts)
    assert [_entry] = CacheEntries.files(ctx.cache_root)
  end

  defp request(path, opts, headers \\ []) do
    conn =
      Enum.reduce(headers, conn(:get, "/#{path}/src/beach.jpg"), fn {name, value}, conn ->
        Plug.Conn.put_req_header(conn, name, value)
      end)

    response = ImagePipe.Plug.call(conn, Caches.plug(opts))
    Caches.await_writes(opts)
    response
  end

  # Entry files and the temporary files of writes in progress.
  defp stored_files(root) do
    root
    |> Path.join("**/*.{entry,tmp}")
    |> Path.wildcard(match_dot: true)
  end

  # `age` counts the seconds since the original was fetched, so it can
  # differ between requests a second apart.
  defp headers(conn), do: conn.resp_headers |> List.keydelete("age", 0) |> Enum.sort()
end
