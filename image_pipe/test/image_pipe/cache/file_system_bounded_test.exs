defmodule ImagePipe.Cache.FileSystemBoundedTest do
  # async: true — each test uses a unique cache root, and the bounded
  # supervision tree derives its Registry name from that root (see
  # FileSystem.registry_name/1), so concurrently-booted trees never clash on a
  # process name.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ImagePipe.Cache.Entry
  alias ImagePipe.Cache.FileSystem
  alias ImagePipe.Cache.FileSystem.Policy
  alias ImagePipe.Cache.FileSystem.Store
  alias ImagePipe.Cache.Key
  alias ImagePipe.Test.CacheEntries
  alias ImagePipe.Test.Caches

  defp key(hash \\ String.duplicate("a", 64)) do
    %Key{
      hash: hash,
      data: [schema_version: 1]
    }
  end

  defp entry(body) do
    %Entry{
      body: body,
      content_type: "image/webp",
      headers: [{"vary", "Accept"}],
      created_at: ~U[2026-04-29 10:15:00Z]
    }
  end

  defp entry_metadata(overrides) do
    struct!(
      ImagePipe.Cache.Entry.Metadata,
      Keyword.merge(
        [
          content_type: "image/webp",
          headers: [{"vary", "Accept"}],
          created_at: ~U[2026-04-29 10:15:00Z],
          output_format: :webp
        ],
        overrides
      )
    )
  end

  # No entry limit unless a test sets `bytes_per_inode`, since the caps here
  # hold a few small entries.
  defp bounded_opts(root, overrides) do
    Keyword.merge([root: root, max_size_bytes: 1_000_000, bytes_per_inode: 0], overrides)
  end

  # Small sketches, like admission_test.exs base_opts/1. Policy tuning reaches
  # only the supervision tree, never the validated cache options.
  defp bounded_child_spec(opts, tuning \\ []) do
    small_sketches = [
      sketch_depth: 4,
      sketch_width: 256,
      doorkeeper_cardinality: 1024,
      doorkeeper_fpr: 0.01
    ]

    FileSystem.child_spec(opts ++ Keyword.merge(small_sketches, tuning))
  end

  defp put_entry(cache_key, %Entry{} = e, opts) do
    metadata =
      entry_metadata(
        content_type: e.content_type,
        headers: e.headers,
        created_at: e.created_at
      )

    with {:ok, state} <- FileSystem.open_sink(cache_key, metadata, opts),
         {:ok, state} <- FileSystem.write_chunk(state, e.body, opts) do
      FileSystem.commit_sink(state, opts)
    end
  end

  # A request's miss counts toward admitting its key's entry.
  defp missed(cache_key, opts) do
    FileSystem.missed(cache_key, opts)
    _state = :sys.get_state(admission_pid(Keyword.fetch!(opts, :root)))
  end

  defp admission_pid(root) do
    [{pid, _}] = Registry.lookup(FileSystem.registry_name(root), root)
    pid
  end

  # The bodies of `cache_key`'s entry files under root.
  defp stored_bodies(root, cache_key) do
    for path <- CacheEntries.files(root),
        String.starts_with?(Path.basename(path), cache_key.hash <> "."),
        do: path |> CacheEntries.read!() |> elem(0)
  end

  # A distinct 64-char lowercase-hex key hash per index, partitioned across
  # different directories (unlike the fixed "aa" helpers above).
  defp distinct_key(index) do
    hash = :crypto.hash(:sha256, "entry-#{index}") |> Base.encode16(case: :lower)
    key(hash)
  end

  # The summed charged bytes (`Policy.charged_bytes/1`) of every entry file
  # under root. This is the on-disk realization of Admission's tracked bytes;
  # the soft-cap invariant says it must stay at or under max_size_bytes.
  defp total_entry_bytes(root) do
    root
    |> CacheEntries.files()
    |> Enum.reduce(0, fn path, acc -> acc + Policy.charged_bytes(File.stat!(path).size) end)
  end

  defp entry_file_count(root), do: root |> CacheEntries.files() |> length()

  setup context do
    root =
      Path.join(System.tmp_dir!(), "image_pipe_fs_bounded_#{System.unique_integer([:positive])}")

    File.rm_rf!(root)
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    Map.put(context, :root, root)
  end

  describe "bytes_per_inode" do
    # Eight 300-byte entries take a 4 KiB block each, 32 KiB in all.
    defp store_tiny_entries(opts) do
      start_supervised!(bounded_child_spec(opts))

      for index <- 1..8,
          do: put_entry(distinct_key(index), entry(String.duplicate("t", 300)), opts)

      entry_file_count(opts[:root])
    end

    test "keeps at most one entry for each inode's worth of the cap", %{root: root} do
      assert store_tiny_entries(root: root, max_size_bytes: 4 * 16_384) == 4
      assert tracked_bytes(admission_pid(root)) == 4 * Policy.charged_bytes(300)
    end

    test "0 sets no entry limit", %{root: root} do
      opts = [root: root, max_size_bytes: 4 * 16_384, bytes_per_inode: 0]
      assert store_tiny_entries(opts) == 8
    end

    test "rejects a negative value before the cache starts", %{root: root} do
      assert {:error, {:invalid_option, :bytes_per_inode, _message}} =
               FileSystem.validate_options(bounded_opts(root, bytes_per_inode: -1))
    end
  end

  test "admitted entry is written and tracked by Admission", %{root: root} do
    opts = bounded_opts(root, max_size_bytes: 1_000_000)
    start_supervised!(bounded_child_spec(opts))

    cache_key = key()
    assert :ok = put_entry(cache_key, entry("encoded image"), opts)

    # The entry's file landed on disk.
    assert stored_bodies(root, cache_key) == ["encoded image"]

    # Admission tracked the candidate.
    assert tracked_bytes(admission_pid(root)) == Policy.charged_bytes(byte_size("encoded image"))

    assert {:hit, hit} = FileSystem.get(cache_key, opts)
    assert hit.body == "encoded image"
  end

  test "rejected (over-cap) entry deletes the written file", %{root: root} do
    # max_size_bytes smaller than the entry forces {:reject, :over_cap}.
    opts = bounded_opts(root, max_size_bytes: 4)
    start_supervised!(bounded_child_spec(opts))

    cache_key = key()
    # commit_sink signals admission rejection so the Sink can record the
    # request-path outcome; the bytes are still cleaned up below.
    assert {:ok, :rejected} = put_entry(cache_key, entry("this body is way over the cap"), opts)

    # The file was cleaned up; nothing untracked remains.
    assert CacheEntries.files(root) == []

    # No accounting for the rejected entry.
    assert tracked_bytes(admission_pid(root)) == 0

    assert FileSystem.get(cache_key, opts) == :miss
  end

  test "get/2 casts a hit descriptor to Admission, synthesizing tracking", %{root: root} do
    bounded = bounded_opts(root, max_size_bytes: 1_000_000)

    # Hold the startup scan until the hit is read, so the hit comes before
    # the scan counts the entry, as on a cold boot.
    prefix = [__MODULE__, :"scan_#{System.unique_integer([:positive])}"]
    test = self()

    :telemetry.attach(
      {__MODULE__, prefix},
      prefix ++ [:cache, :sweep, :start],
      fn _event, _measurements, _metadata, _config ->
        send(test, {:scan_started, self()})

        receive do
          :continue_scan -> :ok
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, prefix}) end)
    start_supervised!(bounded_child_spec(bounded ++ [telemetry_prefix: prefix]))
    assert_receive {:scan_started, scan}

    cache_key = key()

    # Place the entry on disk WITHOUT going through this root's Admission, so
    # it is not yet tracking it: write it through a cache on a staging root
    # and copy it into place.
    staging = root <> "_staging"
    on_exit(fn -> File.rm_rf!(staging) end)

    paths =
      Caches.write!([root: staging], cache_key, entry_metadata([]), "encoded image")

    dir = Path.join(root, Path.relative_to(paths.dir, staging))
    File.mkdir_p!(dir)
    File.cp_r!(paths.dir, dir)

    pid = admission_pid(root)
    assert tracked_bytes(pid) == 0

    # A bounded get hits and casts the descriptor to Admission.
    assert {:hit, hit} = FileSystem.get(cache_key, bounded)
    assert hit.body == "encoded image"

    # The async hit cast is handled before :sys.get_state/1 in tracked_bytes/1.
    assert tracked_bytes(pid) == Policy.charged_bytes(byte_size("encoded image"))

    # The scan then finds the entry already counted.
    send(scan, :continue_scan)
    FileSystem.Admission.await_scan(pid)
    assert tracked_bytes(pid) == Policy.charged_bytes(byte_size("encoded image"))
  end

  test "a write without an Admission process fails and leaves nothing on disk", %{root: root} do
    # No supervision tree started: an uncounted entry would grow the cache
    # past its cap, so the write is reported as failed, not stored.
    opts = bounded_opts(root, max_size_bytes: 1_000_000)

    cache_key = key()
    assert {:error, :admission_unavailable} = put_entry(cache_key, entry("encoded image"), opts)

    assert CacheEntries.files(root) == []
    assert FileSystem.get(cache_key, opts) == :miss
  end

  test "cycling ~1.5x cap worth of entries keeps on-disk bytes within the cap",
       %{root: root} do
    # A cap of ten 10 KB bodies: 15 distinct entries = 1.5x cap. Admission must
    # reject or evict enough that on-disk body bytes never exceed the cap.
    body_size = 10_000
    cap = 10 * Policy.charged_bytes(body_size)
    count = 15

    opts = bounded_opts(root, max_size_bytes: cap)
    start_supervised!(bounded_child_spec(opts))

    body = String.duplicate("x", body_size)

    for i <- 1..count do
      cache_key = distinct_key(i)
      # Each commit is either admitted (:ok) or declined ({:ok, :rejected})
      # once the cache fills; both clean up to a consistent on-disk state.
      assert put_entry(cache_key, entry(body), opts) in [:ok, {:ok, :rejected}]
      # commit_bounded admits synchronously, so disk is consistent here.
      assert total_entry_bytes(root) <= cap
    end

    # Final state: the cache filled and shed load — fewer than all 15 bodies
    # remain, and total usage is within the cap.
    assert entry_file_count(root) < count
    assert total_entry_bytes(root) <= cap

    # Admission's accounting agrees with the on-disk realization.
    tracked = tracked_bytes(admission_pid(root))
    assert tracked <= cap
    assert tracked == total_entry_bytes(root)
  end

  test "growing a cached body keeps disk usage within the cap", %{root: root} do
    cap = 2 * Policy.charged_bytes(4096) + 4096
    opts = bounded_opts(root, max_size_bytes: cap)
    start_supervised!(bounded_child_spec(opts))

    # Each body leaves room in its last block for its metadata.
    original = String.duplicate("a", 4096 - 1024)
    replacement = String.duplicate("c", 3 * 4096 - 1024)
    cache_key = key()

    assert :ok = put_entry(cache_key, entry(original), opts)
    assert :ok = put_entry(distinct_key(2), entry(String.duplicate("b", 4096 - 1024)), opts)
    missed(cache_key, opts)
    assert :ok = put_entry(cache_key, entry(replacement), opts)

    assert total_entry_bytes(root) <= cap
    assert tracked_bytes(admission_pid(root)) == total_entry_bytes(root)
    assert stored_bodies(root, cache_key) == [replacement]
    assert {:hit, %{body: ^replacement}} = FileSystem.get(cache_key, opts)
  end

  test "admission evicts only enough bytes to cover the free-space deficit", %{root: root} do
    opts = bounded_opts(root, max_size_bytes: 2 * Policy.charged_bytes(4096) + 4096)
    start_supervised!(bounded_child_spec(opts))

    # Each body leaves room in its last block for its metadata.
    assert :ok = put_entry(distinct_key(1), entry(String.duplicate("a", 4096 - 1024)), opts)
    assert :ok = put_entry(distinct_key(2), entry(String.duplicate("b", 4096 - 1024)), opts)
    candidate = distinct_key(3)
    body = String.duplicate("c", 2 * 4096 - 1024)

    assert {:ok, :rejected} = put_entry(candidate, entry(body), opts)
    missed(candidate, opts)
    assert :ok = put_entry(candidate, entry(body), opts)
    remaining = Policy.charged_bytes(4096) + Policy.charged_bytes(2 * 4096)
    assert total_entry_bytes(root) == remaining
    assert tracked_bytes(admission_pid(root)) == remaining
    assert {:hit, %{body: ^body}} = FileSystem.get(candidate, opts)
  end

  test "admission evicts the lowest-scoring entry", %{root: root} do
    opts = bounded_opts(root, max_size_bytes: 2 * Policy.charged_bytes(40))
    start_supervised!(bounded_child_spec(opts))
    unpopular = distinct_key(1)
    popular = distinct_key(2)
    candidate = distinct_key(3)

    assert :ok = put_entry(unpopular, entry(String.duplicate("a", 40)), opts)
    assert :ok = put_entry(popular, entry(String.duplicate("b", 40)), opts)
    assert {:hit, _} = FileSystem.get(popular, opts)
    assert {:ok, :rejected} = put_entry(candidate, entry(String.duplicate("c", 30)), opts)
    missed(candidate, opts)
    assert :ok = put_entry(candidate, entry(String.duplicate("c", 30)), opts)

    assert FileSystem.get(unpopular, opts) == :miss
    assert {:hit, _} = FileSystem.get(popular, opts)
  end

  test "a popular entry evicts every victim it needs before it's stored", %{
    root: root
  } do
    cap = 200 * Policy.charged_bytes(50)
    opts = bounded_opts(root, max_size_bytes: cap)
    start_supervised!(bounded_child_spec(opts))
    pid = admission_pid(root)
    FileSystem.Admission.await_scan(pid)

    # 200 never-requested 50-byte entries fill the cache, so admitting an
    # entry charged as much as 100 of them takes 100 victims.
    for index <- 1..200 do
      assert :ok = put_entry(distinct_key(index), entry(String.duplicate("s", 50)), opts)
    end

    candidate = distinct_key(0)
    body = String.duplicate("l", 100 * Policy.charged_bytes(50) - 4096)

    results =
      for _request <- 1..3 do
        missed(candidate, opts)
        put_entry(candidate, entry(body), opts)
      end

    assert :ok in results

    assert tracked_bytes(pid) <= cap
    assert total_entry_bytes(root) == tracked_bytes(pid)
    assert {:hit, %{body: ^body}} = FileSystem.get(candidate, opts)
  end

  property "replacement sequences preserve the disk budget and accounting", %{root: root} do
    check all(
            writes <-
              list_of(tuple({integer(1..3), integer(1..100)}), min_length: 5, max_length: 20),
            max_runs: 30
          ) do
      cache_root = Path.join(root, Integer.to_string(System.unique_integer([:positive])))
      # Room for the largest body and its metadata.
      cap = Policy.charged_bytes(101 * 1024)
      opts = bounded_opts(cache_root, max_size_bytes: cap)
      start_supervised!(bounded_child_spec(opts), id: cache_root)

      Enum.reduce(writes, %{}, fn {index, size}, stored ->
        cache_key = distinct_key(index)
        body = String.duplicate(Integer.to_string(index), size * 1024)
        result = put_entry(cache_key, entry(body), opts)
        assert result in [:ok, {:ok, :rejected}]
        assert total_entry_bytes(cache_root) <= cap
        assert tracked_bytes(admission_pid(cache_root)) == total_entry_bytes(cache_root)
        assert tracked_hashes(admission_pid(cache_root)) == entry_hashes(cache_root)

        # A rejected replacement keeps the entry it would have replaced,
        # unless an earlier write evicted it.
        case {result, FileSystem.get(cache_key, opts)} do
          {:ok, {:hit, hit}} ->
            assert hit.body == body
            Map.put(stored, index, body)

          {{:ok, :rejected}, {:hit, hit}} ->
            assert hit.body == Map.fetch!(stored, index)
            stored

          {{:ok, :rejected}, :miss} ->
            stored
        end
      end)

      stop_supervised!(cache_root)
    end
  end

  test "a rejected replacement keeps the entry it would have replaced", %{root: root} do
    # The popular body leaves room in its second block for its metadata.
    stored = Policy.charged_bytes(20) + Policy.charged_bytes(2 * 4096)
    opts = bounded_opts(root, max_size_bytes: stored + 4096)
    start_supervised!(bounded_child_spec(opts))
    cache_key = key()
    popular = distinct_key(2)
    original = String.duplicate("a", 20)
    replacement = String.duplicate("b", 3 * 4096)

    assert :ok = put_entry(cache_key, entry(original), opts)
    assert :ok = put_entry(popular, entry(String.duplicate("p", 2 * 4096 - 1024)), opts)

    for _hit <- 1..2 do
      assert {:hit, _} = FileSystem.get(popular, opts)
    end

    # The replacement needs the popular entry's bytes and loses the gate.
    assert {:ok, :rejected} = put_entry(cache_key, entry(replacement), opts)
    assert {:hit, %{body: ^original}} = FileSystem.get(cache_key, opts)
    assert stored_bodies(root, cache_key) == [original]
    assert total_entry_bytes(root) == stored
    assert tracked_bytes(admission_pid(root)) == stored
  end

  test "re-committing the same key with a new body deletes the old file", %{root: root} do
    opts = bounded_opts(root, max_size_bytes: 1_000_000)
    start_supervised!(bounded_child_spec(opts))

    cache_key = key()
    assert :ok = put_entry(cache_key, entry("first body"), opts)
    assert stored_bodies(root, cache_key) == ["first body"]

    # Same key, new content → a new entry file. The superseded file is
    # deleted after the publish.
    assert :ok = put_entry(cache_key, entry("second body"), opts)

    assert stored_bodies(root, cache_key) == ["second body"]

    assert {:hit, hit} = FileSystem.get(cache_key, opts)
    assert hit.body == "second body"

    # Accounting tracks only the current body, not both.
    assert tracked_bytes(admission_pid(root)) == Policy.charged_bytes(byte_size("second body"))
  end

  test "two caches with distinct roots coexist in one VM", %{root: root} do
    other_root = root <> "_second"
    File.mkdir_p!(other_root)
    on_exit(fn -> File.rm_rf!(other_root) end)

    opts_a = bounded_opts(root, max_size_bytes: 1_000_000)
    opts_b = bounded_opts(other_root, max_size_bytes: 1_000_000)

    # Both supervision trees boot without clashing on a Registry process name:
    # each derives its Registry from its own root.
    start_supervised!(bounded_child_spec(opts_a), id: :cache_a)
    start_supervised!(bounded_child_spec(opts_b), id: :cache_b)

    refute FileSystem.registry_name(root) == FileSystem.registry_name(other_root)

    cache_key = key()
    assert :ok = put_entry(cache_key, entry("body a"), opts_a)
    assert :ok = put_entry(cache_key, entry("body b"), opts_b)

    # Each cache tracks and serves its own body independently.
    assert {:hit, %{body: "body a"}} = FileSystem.get(cache_key, opts_a)
    assert {:hit, %{body: "body b"}} = FileSystem.get(cache_key, opts_b)

    assert tracked_bytes(admission_pid(root)) == Policy.charged_bytes(byte_size("body a"))
    assert tracked_bytes(admission_pid(other_root)) == Policy.charged_bytes(byte_size("body b"))
  end

  defp tracked_bytes(pid), do: :sys.get_state(pid).stored_bytes

  defp tracked_hashes(pid) do
    state = :sys.get_state(pid)

    for {hash, _size, _cost, _body_sha256, _meta} <- :ets.tab2list(state.entries),
        into: MapSet.new(),
        do: Base.encode16(hash, case: :lower)
  end

  defp entry_hashes(root) do
    for path <- CacheEntries.files(root), into: MapSet.new() do
      {:ok, %{key_hash: hash}} = Store.parse_filename(Path.basename(path))
      hash
    end
  end
end
