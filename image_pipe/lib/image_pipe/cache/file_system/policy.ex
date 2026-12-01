defmodule ImagePipe.Cache.FileSystem.Policy do
  @moduledoc false

  @type descriptor :: %{
          required(:key_hash) => binary(),
          required(:size_bytes) => non_neg_integer(),
          required(:meta_bytes) => pos_integer(),
          required(:cost_us) => non_neg_integer(),
          optional(atom()) => term()
        }

  @block 4096

  @doc false
  def default_bytes_per_inode, do: 16_384

  @doc """
  The bytes an entry counts against the cap, from its file's length: the
  body and the metadata after it, rounded up together to whole 4 KiB
  blocks. Filesystems allocate whole blocks, so a 30-byte BlurHash takes as
  much disk as a 4 KiB body. Erlang can't read a filesystem's block size,
  so 4 KiB, the default on ext4, XFS, and APFS, is assumed.
  """
  @spec charged_bytes(pos_integer()) :: pos_integer()
  def charged_bytes(file_bytes) when file_bytes > 0,
    do: div(file_bytes + @block - 1, @block) * @block

  @doc "The bytes `descriptor`'s entry counts against the cap (see `charged_bytes/1`)."
  @spec charged(descriptor()) :: pos_integer()
  def charged(%{size_bytes: size, meta_bytes: meta}), do: charged_bytes(size + meta)

  @doc """
  The most entries a cache of `max_size_bytes` keeps, so that its files need
  no more inodes than a filesystem with one inode per `bytes_per_inode` has
  for that many bytes. Each entry is one file. A filesystem with a fixed
  inode count, such as ext4, runs out of files at one per `bytes_per_inode`
  of its size, and Erlang can't read that count, so `bytes_per_inode` comes
  from the cache option. `0` means no limit.
  """
  @spec max_entries(pos_integer(), non_neg_integer()) :: pos_integer() | :infinity
  def max_entries(_max_size_bytes, 0), do: :infinity

  def max_entries(max_size_bytes, bytes_per_inode),
    do: max(div(max_size_bytes, bytes_per_inode), 1)

  @doc """
  Compute the cost-aware score for an entry given its frequency.

  score = freq × effective_cost / charged_bytes

  effective_cost = cost_us when cost_us > 0, else charged_bytes (size-neutral
  fallback that collapses scoring to freq alone).
  """
  @spec score(descriptor(), non_neg_integer()) :: float()
  def score(%{cost_us: cost_us} = descriptor, freq) do
    charged = charged(descriptor)
    effective_cost = if cost_us > 0, do: cost_us, else: charged
    freq * effective_cost / charged
  end

  @doc """
  Ranks an entry for eviction, lowest first. Counting one more sighting than
  the sketch holds keeps cost in the ranking for entries not seen since a
  restart, whose frequency is 0.
  """
  @spec victim_score(descriptor(), non_neg_integer()) :: float()
  def victim_score(descriptor, freq), do: score(descriptor, freq + 1)

  @doc """
  Compute the weighted-average value-per-byte across a list of victim
  descriptors. Weighting is by charged bytes. Returns 0.0 for empty input.

  freq_fn maps a descriptor's key_hash to its current frequency.
  """
  @spec weighted_avg_score([descriptor()], (binary() -> non_neg_integer())) :: float()
  def weighted_avg_score([], _freq_fn), do: 0.0

  def weighted_avg_score(victims, freq_fn) when is_list(victims) do
    {numerator, denominator} =
      Enum.reduce(victims, {0, 0}, fn v, {num, den} ->
        freq = freq_fn.(v.key_hash)
        charged = charged(v)
        effective_cost = if v.cost_us > 0, do: v.cost_us, else: charged
        {num + freq * effective_cost, den + charged}
      end)

    if denominator == 0, do: 0.0, else: numerator / denominator
  end

  @doc """
  Decide whether a candidate should be admitted given the victims it would
  displace. Empty victim list (free space available) always admits.

  freq_fn maps a key_hash to its current frequency estimate.
  """
  @spec admit?(descriptor(), [descriptor()], (binary() -> non_neg_integer())) :: boolean()
  def admit?(_candidate, [], _freq_fn), do: true

  def admit?(candidate, victims, freq_fn) do
    candidate_freq = freq_fn.(candidate.key_hash)
    score(candidate, candidate_freq) > weighted_avg_score(victims, freq_fn)
  end
end
