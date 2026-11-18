defmodule ImagePipe.Security.Signature do
  # HMAC signing and verification for ImagePipe URLs.
  #
  # `verify/3` runs before lexing. Its `sig_segment` and `signed_path` come
  # directly from `ImagePipe.API.Path.split_signature/1`. The MAC covers
  # raw bytes from the slash after the signature through the mount-relative
  # path's end, excluding the query. Neither function normalizes the path:
  # duplicate slashes affect the signature and may be rejected later by parsing.
  #
  # Configuration validation decodes and redacts the ordered signing keys. `sign/2` uses the
  # first; verification tries each with `:crypto.hash_equals/2` and
  # returns the matching index, exposed as `:sig_key_index` telemetry for key rotation.
  #
  # `sign/2` truncates the MAC to `:signature_bytes`. Verification accepts any
  # truncation from `:signature_bytes` up to the full 32 bytes, so lowering the
  # setting keeps URLs signed at a longer length valid.
  @moduledoc false

  @mac_bytes 32

  @type config :: keyword()

  @doc """
  Verifies `sig_segment` (as returned by `ImagePipe.API.Path.split_signature/1`) against
  `signed_path` under the configured ordered key list.

  Returns `{:ok, nil}` when no keys or signature are present, and
  `{:ok, key_index}` when a signature matches.
  """
  @spec verify(sig_segment :: String.t() | nil, signed_path :: String.t(), config()) ::
          {:ok, key_index :: non_neg_integer() | nil}
          | {:error, :missing_signature | :invalid_signature | :signature_without_keys}
  def verify(sig_segment, signed_path, config) do
    keys = raw_keys(config)
    do_verify(keys, sig_segment, signed_path, config)
  end

  defp do_verify([], nil, _signed_path, _config), do: {:ok, nil}
  defp do_verify([], _sig_segment, _signed_path, _config), do: {:error, :signature_without_keys}
  defp do_verify([_ | _], nil, _signed_path, _config), do: {:error, :missing_signature}

  defp do_verify(keys, sig_segment, signed_path, config) do
    case decode_signature(sig_segment, Keyword.fetch!(config, :signature_bytes)) do
      {:ok, decoded} ->
        case matching_key_index(decoded, signed_path, keys) do
          nil -> {:error, :invalid_signature}
          index -> {:ok, index}
        end

      :error ->
        {:error, :invalid_signature}
    end
  end

  @doc """
  Signs `path` with the first configured key — used by URL helpers and
  tests, never by the verification path.
  """
  @spec sign(path :: String.t(), config()) :: String.t()
  def sign(path, config) do
    [first_key | _rest] = raw_keys(config)

    first_key
    |> mac_for(path)
    |> binary_part(0, Keyword.fetch!(config, :signature_bytes))
    |> Base.url_encode64(padding: false)
  end

  # -- key material ---------------------------------------------------------

  defp raw_keys(config) do
    Keyword.fetch!(config, :keys).values
  end

  # -- signature decode/encode -----------------------------------------------

  # Base64url decoding ignores the two unused bits of the last character, so
  # re-encode and require the exact spelling: one valid signature per length.
  defp decode_signature(sig, min_bytes) do
    with {:ok, decoded} when byte_size(decoded) in min_bytes..@mac_bytes//1 <-
           Base.url_decode64(sig, padding: false),
         ^sig <- Base.url_encode64(decoded, padding: false) do
      {:ok, decoded}
    else
      _invalid -> :error
    end
  end

  defp matching_key_index(decoded_signature, signed_path, keys) do
    keys
    |> Enum.with_index()
    |> Enum.find_value(fn {key, index} ->
      expected = key |> mac_for(signed_path) |> binary_part(0, byte_size(decoded_signature))

      if :crypto.hash_equals(decoded_signature, expected) do
        index
      end
    end)
  end

  defp mac_for(key, signed_path), do: :crypto.mac(:hmac, :sha256, key, signed_path)
end
