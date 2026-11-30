defmodule ImagePipe.Test.CacheEntries do
  @moduledoc false
  # Reads and plants FileSystem cache entry files: the body, then the
  # encoded metadata, under the name `Store.entry_filename/5` builds.

  use Boundary, top_level?: true, check: [out: false]

  alias ImagePipe.Cache.FileSystem.Store

  @doc "The entry files under `root`, sorted."
  def files(root), do: root |> Path.join("*/*.entry") |> Path.wildcard() |> Enum.sort()

  @doc "The body and decoded metadata of the entry file at `path`."
  def read!(path) do
    {:ok, %{size_bytes: size, meta_bytes: meta}} = Store.parse_filename(Path.basename(path))
    <<body::binary-size(^size), trailer::binary-size(^meta)>> = File.read!(path)
    {body, :erlang.binary_to_term(trailer)}
  end

  @doc """
  Writes an entry file for `hash` holding `body` and `metadata`, with the
  version, size, digest, and cost fields filled in unless `metadata` sets
  them, and returns its path.
  """
  def write!(root, hash, body, metadata) do
    sha = :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)
    cost = Map.get(metadata, :cost_us, 0)

    trailer =
      %{
        metadata_version: Store.metadata_version(),
        body_byte_size: byte_size(body),
        body_sha256: sha,
        cost_us: cost
      }
      |> Map.merge(metadata)
      |> :erlang.term_to_binary([:deterministic])

    dir = Path.join(root, binary_part(hash, 0, 2))
    File.mkdir_p!(dir)
    filename = Store.entry_filename(hash, sha, byte_size(body), cost, byte_size(trailer))
    path = Path.join(dir, filename)
    File.write!(path, [body, trailer])
    path
  end

  @doc "The path of `hash`'s only entry file in the cache `cache_opts` configures."
  def file!(cache_opts, hash) do
    {:ok, paths} = Store.paths_from_hash(hash, cache_opts)
    [filename] = Store.entry_filenames(paths.dir, hash)
    Path.join(paths.dir, filename)
  end

  @doc """
  Replaces the metadata of `hash`'s entry with what `fun` returns for it.
  The metadata's length is in the file's name, so the entry gets a new
  file, as a replace would leave it. Returns its path.
  """
  def update_metadata!(cache_opts, hash, fun) do
    path = file!(cache_opts, hash)
    {body, metadata} = read!(path)
    File.rm!(path)
    write!(Keyword.fetch!(cache_opts, :root), hash, body, fun.(metadata))
  end

  @doc "Overwrites the metadata of the entry file at `path` with bytes that don't decode."
  def corrupt_metadata!(path) do
    {:ok, %{size_bytes: size, meta_bytes: meta}} = Store.parse_filename(Path.basename(path))
    {:ok, io} = :file.open(path, [:read, :write, :binary, :raw])
    :ok = :file.pwrite(io, size, :binary.copy("x", meta))
    :ok = :file.close(io)
    path
  end

  @doc "Moves `path`'s modification time two hours back, past the sweep's grace period."
  def age!(path) do
    File.touch!(path, System.os_time(:second) - 7200)
    path
  end
end
