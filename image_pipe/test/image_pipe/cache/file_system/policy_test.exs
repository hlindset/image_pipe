defmodule ImagePipe.Cache.FileSystem.PolicyTest do
  use ExUnit.Case, async: true

  alias ImagePipe.Cache.FileSystem.Policy

  defp descriptor(opts) do
    %{
      key_hash: Keyword.get(opts, :key_hash, "h"),
      size_bytes: Keyword.fetch!(opts, :size_bytes),
      meta_bytes: Keyword.get(opts, :meta_bytes, 1),
      body_sha256: Keyword.get(opts, :body_sha256, "s"),
      cost_us: Keyword.get(opts, :cost_us, 1000)
    }
  end

  describe "charged_bytes/1" do
    test "rounds the file up to whole 4 KiB blocks" do
      assert Policy.charged_bytes(1) == 4096
      assert Policy.charged_bytes(4096) == 4096
      assert Policy.charged_bytes(4097) == 8192
    end
  end

  describe "charged/1" do
    test "rounds the body and the metadata after it up together" do
      assert Policy.charged(descriptor(size_bytes: 3000, meta_bytes: 1000)) == 4096
      assert Policy.charged(descriptor(size_bytes: 3500, meta_bytes: 1000)) == 8192
    end
  end

  describe "max_entries/2" do
    test "is the inodes the cap's bytes stand for, at one file an entry" do
      assert Policy.max_entries(1_048_576, 16_384) == 64
      assert Policy.max_entries(1_000_000, 16_384) == 61
      assert Policy.max_entries(1_048_576, 4096) == 256
    end

    test "is at least one entry" do
      assert Policy.max_entries(8192, 16_384) == 1
    end

    test "is unlimited when bytes_per_inode is 0" do
      assert Policy.max_entries(1_048_576, 0) == :infinity
    end
  end

  describe "score/2" do
    test "is a float for normal inputs" do
      d = descriptor(size_bytes: 1_000, cost_us: 10_000)
      assert is_float(Policy.score(d, _freq = 3))
    end

    test "captures value-per-byte" do
      small_expensive = descriptor(size_bytes: 1_000, cost_us: 50_000)
      large_cheap = descriptor(size_bytes: 1_000_000, cost_us: 50_000)

      assert Policy.score(small_expensive, 1) > Policy.score(large_cheap, 1)
    end

    test "cost_us=0 falls back to size_bytes (frequency-only scoring)" do
      d = descriptor(size_bytes: 1_000_000, cost_us: 0)
      # Expected: score = freq * size / size = freq (as float)
      assert_in_delta Policy.score(d, 5), 5.0, 0.0001
    end

    test "scores an empty body by its metadata's block" do
      d = descriptor(size_bytes: 0, cost_us: 1000)
      assert is_float(Policy.score(d, 1))
    end
  end

  describe "victim_score/2" do
    test "ranks unseen entries by cost per byte" do
      cheap = descriptor(key_hash: "a", size_bytes: 1_000, cost_us: 1_000)
      dear = descriptor(key_hash: "b", size_bytes: 1_000, cost_us: 50_000)

      assert Policy.victim_score(cheap, 0) < Policy.victim_score(dear, 0)
    end

    test "ranks a seen entry above the same entry unseen" do
      entry = descriptor(key_hash: "a", size_bytes: 1_000, cost_us: 1_000)
      assert Policy.victim_score(entry, 0) < Policy.victim_score(entry, 3)
    end
  end

  describe "weighted_avg_score/2" do
    test "returns 0.0 for empty victim list" do
      assert Policy.weighted_avg_score([], fn _ -> 0 end) == 0.0
    end

    test "computes value-per-byte across a victim set" do
      v1 = descriptor(size_bytes: 4096, cost_us: 1_000)
      v2 = descriptor(size_bytes: 3 * 4096, cost_us: 2_000)
      freq_fn = fn _ -> 1 end

      # sum(freq * cost) = 1*1000 + 1*2000 = 3000
      # sum(charged) = 8192 + 16384 = 24576
      charged = Policy.charged(v1) + Policy.charged(v2)
      assert_in_delta Policy.weighted_avg_score([v1, v2], freq_fn), 3000 / charged, 0.0001
    end
  end

  describe "admit?/3" do
    test "admits when candidate score exceeds weighted-average victim score" do
      candidate = descriptor(key_hash: "c", size_bytes: 100, cost_us: 50_000)
      victims = [descriptor(key_hash: "v", size_bytes: 100, cost_us: 1_000)]
      freq_fn = fn _ -> 1 end

      assert Policy.admit?(candidate, victims, freq_fn) == true
    end

    test "rejects when candidate score is below weighted-average victim score" do
      candidate = descriptor(key_hash: "c", size_bytes: 100, cost_us: 1_000)
      victims = [descriptor(key_hash: "v", size_bytes: 100, cost_us: 50_000)]
      freq_fn = fn _ -> 1 end

      assert Policy.admit?(candidate, victims, freq_fn) == false
    end

    test "admits unconditionally when victim list is empty (no comparison needed)" do
      candidate = descriptor(size_bytes: 100, cost_us: 1)
      assert Policy.admit?(candidate, [], fn _ -> 0 end) == true
    end
  end
end
