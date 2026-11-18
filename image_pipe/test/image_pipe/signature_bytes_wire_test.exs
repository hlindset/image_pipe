defmodule ImagePipe.SignatureBytesWireTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias ImagePipe, as: IP
  alias ImagePipe.SourceTest.RootHTTPAdapter
  alias ImagePipe.Test.CacheObserver
  alias ImagePipe.Test.Caches

  @key Base.encode16(:binary.copy(<<71>>, 32))

  setup do
    body = Image.new!(60, 40, color: [80, 120, 160]) |> Image.write!(:memory, suffix: ".png")
    pid = self()

    origin = fn conn ->
      send(pid, :source_fetch)
      conn |> put_resp_content_type("image/png") |> send_resp(200, body)
    end

    sources = [
      path: [
        adapter: RootHTTPAdapter,
        match: :path,
        options: [root_url: "http://origin.test", req_options: [plug: origin]]
      ]
    ]

    %{sources: sources}
  end

  defp mount(sources, signature_bytes) do
    Caches.plug(
      CacheObserver.observe(keys: [@key], signature_bytes: signature_bytes, sources: sources)
    )
  end

  defp sign(path, signature_bytes),
    do: IP.URL.sign_path(path, IP.URL.config(keys: [@key], signature_bytes: signature_bytes))

  defp get(path, mount), do: conn(:get, path) |> IP.Plug.call(mount)

  test "a server with signature_bytes: 16 serves short and full-length signatures alike", %{
    sources: sources
  } do
    mount = mount(sources, 16)

    short = sign("/w=30/src/photo.png", 16)
    assert "/sig=" <> <<_sig::binary-size(22), "/w=30/src/photo.png">> = short

    response = get(short, mount)
    assert response.status == 200
    assert Image.width(Image.from_binary!(response.resp_body)) == 30
    assert_received {:cache_lookup, _entry, key}

    response = get(sign("/w=30/src/photo.png", 32), mount)
    assert response.status == 200
    assert_received {:cache_lookup, _entry, ^key}
  end

  test "a signature shorter than the server's signature_bytes is refused before any fetch", %{
    sources: sources
  } do
    response = get(sign("/w=30/src/photo.png", 16), mount(sources, 32))

    assert response.status == 403
    assert response.resp_body == "invalid signature"
    refute_received :source_fetch
    refute_received {:cache_lookup, _entry, _key}
  end
end
