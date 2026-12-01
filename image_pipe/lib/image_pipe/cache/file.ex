defmodule ImagePipe.Cache.File do
  # A cache body: the first `size` bytes of an entry file, which holds the
  # entry's metadata after it. Entry files are hashed and synced to disk when
  # written and never rewritten in place, so a hit checks only the file's
  # length, which catches truncation. Close it after delivery, including HEAD
  # and 304.
  #
  # A body read from disk is open. A remembered one isn't touched: the
  # cache's record of it says it exists, and delivery sends it by path. A
  # body evicted since has no descriptor to read it from, so `forget/1` drops
  # the remembered row and the request reads the entry again. Something
  # outside ImagePipe that truncates a body in place isn't caught on a
  # remembered hit.
  @moduledoc false
  @enforce_keys [:io, :size, :length, :path]
  defstruct @enforce_keys ++ [remembered: nil]

  @type t :: %__MODULE__{
          io: :file.io_device() | nil,
          size: non_neg_integer(),
          length: pos_integer(),
          path: Path.t(),
          remembered: {Path.t(), String.t()} | nil
        }
  @chunk_size 65_536

  alias ImagePipe.Cache.FileSystem.Memo

  @doc false
  # `length` is the entry file's, the body's `size` and its metadata's.
  def open(path, size, length) do
    case :file.open(path, [:read, :binary, :raw]) do
      {:ok, io} -> check_length(%__MODULE__{io: io, size: size, length: length, path: path})
      {:error, :enoent} -> :miss
      {:error, reason} -> {:error, {:body_read, reason}}
    end
  end

  @doc false
  def remembered(path, size, length, root, key_hash),
    do: %__MODULE__{
      io: nil,
      size: size,
      length: length,
      path: path,
      remembered: {root, key_hash}
    }

  # Opens a remembered body, forgetting it if it won't open.
  @doc false
  def ensure_open(%__MODULE__{io: nil} = file) do
    case open(file.path, file.size, file.length) do
      {:ok, opened} ->
        {:ok, opened}

      failure ->
        forget(file)
        failure
    end
  end

  def ensure_open(%__MODULE__{} = file), do: {:ok, file}

  @doc false
  def forget(%__MODULE__{remembered: {root, key_hash}}), do: Memo.drop(root, key_hash)
  def forget(%__MODULE__{}), do: :ok

  defp check_length(file) do
    case :file.read_file_info(file.io, time: :posix) do
      {:ok, info} when elem(info, 1) == file.length ->
        {:ok, file}

      {:ok, _info} ->
        invalid(file, :body_byte_size_mismatch)

      {:error, _reason} ->
        invalid(file, :body_read_failed)
    end
  end

  defp invalid(file, reason) do
    close(file)
    {:error, {:invalid_metadata, reason}}
  end

  # A remembered body is opened for the stream and closed when it ends. The
  # stream reads by offset and stops at the end of the body, before the
  # metadata.
  def stream(%__MODULE__{io: nil} = file) do
    Stream.resource(
      fn ->
        case ensure_open(file) do
          {:ok, opened} ->
            {opened.io, 0, opened.size}

          _failure ->
            raise File.Error, reason: :enoent, action: "open cached body", path: file.path
        end
      end,
      &read_chunk/1,
      fn {io, _offset, _size} -> :file.close(io) end
    )
  end

  def stream(%__MODULE__{io: io, size: size}),
    do: Stream.resource(fn -> {io, 0, size} end, &read_chunk/1, fn _state -> :ok end)

  defp read_chunk({_io, size, size} = state), do: {:halt, state}

  defp read_chunk({io, offset, size}) do
    case :file.pread(io, offset, min(@chunk_size, size - offset)) do
      {:ok, bytes} -> {[bytes], {io, offset + byte_size(bytes), size}}
      :eof -> raise File.Error, reason: :eof, action: "read cached body"
      {:error, reason} -> raise File.Error, reason: reason, action: "read cached body"
    end
  end

  def close(%__MODULE__{io: nil}), do: :ok
  def close(%__MODULE__{io: io}), do: :file.close(io)
end
