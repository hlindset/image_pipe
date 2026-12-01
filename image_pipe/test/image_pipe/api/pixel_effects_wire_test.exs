defmodule ImagePipe.API.PixelEffectsWireTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias ImagePipe.SourceTest.RootHTTPAdapter
  alias ImagePipe.Test.Orientation1TwinOrigin
  alias ImagePipe.Test.OrientedFrameOrigin
  alias Vix.Vips.Image, as: VipsImage
  alias Vix.Vips.Operation

  setup do
    source =
      Image.new!(47, 71, color: [80, 120, 160])
      |> Image.Draw.rect!(3, 5, 19, 27, color: [200, 70, 40])
      |> Image.Draw.rect!(24, 34, 17, 29, color: [40, 180, 90])
      |> Image.blur!(sigma: 1.0)

    body = Image.write!(source, :memory, suffix: ".png")
    %{body: body, config: mount(png_origin(body))}
  end

  for effect <- [
        "sharpen=2",
        "pixelate=7",
        "monochrome=0.8",
        "duotone=0.8,123456,efab89",
        "brightness=40",
        "contrast=1.8",
        "saturation=0.2",
        "colorize=0.5,red",
        "gradient=0.8,black,right,0.2,0.8"
      ] do
    test "#{effect} changes pixels without geometry", %{config: config} do
      baseline = image("", config)
      changed = image(unquote(effect), config)
      assert dimensions(changed) == dimensions(baseline)
      refute pixels(changed) == pixels(baseline)
    end
  end

  test "brightness has the same effect on a 16-bit image" do
    source = Image.new!(8, 8, color: [80, 120, 160])
    eight_bit = source |> Image.write!(:memory, suffix: ".png") |> png_origin() |> mount()

    sixteen_bit =
      source
      |> Operation.cast!(:VIPS_FORMAT_USHORT)
      |> Operation.linear!([257.0], [0.0])
      |> Operation.cast!(:VIPS_FORMAT_USHORT)
      |> Operation.copy!(interpretation: :VIPS_INTERPRETATION_RGB16)
      |> Image.write!(:memory, suffix: ".png")
      |> png_origin()
      |> mount()

    assert image("brightness=40", eight_bit) |> Image.get_pixel!(4, 4) == [120, 160, 200]

    deep = image("hdr=preserve/brightness=40", sixteen_bit)
    assert VipsImage.format(deep) == :VIPS_FORMAT_USHORT
    assert Image.get_pixel!(deep, 4, 4) == [120 * 257, 160 * 257, 200 * 257]
  end

  for effect <- ["monochrome=0.8", "duotone=0.8,202020,f0f0f0"] do
    test "#{effect} with neutral colors keeps a gray image gray" do
      gray = Image.new!(8, 8, color: [100]) |> Image.Draw.rect!(0, 0, 4, 8, color: [200])

      rgb =
        Image.new!(8, 8, color: [100, 100, 100])
        |> Image.Draw.rect!(0, 0, 4, 8, color: [200, 200, 200])

      gray_config = gray |> Image.write!(:memory, suffix: ".png") |> png_origin() |> mount()
      rgb_config = rgb |> Image.write!(:memory, suffix: ".png") |> png_origin() |> mount()

      toned = image(unquote(effect), gray_config)
      reference = image(unquote(effect), rgb_config)

      assert Image.bands(toned) == 1
      refute pixels(toned) == pixels(image("", gray_config))

      for x <- [1, 6] do
        [value] = Image.get_pixel!(toned, x, 4)
        [red, _green, _blue] = Image.get_pixel!(reference, x, 4)
        assert abs(value - red) <= 1
      end
    end
  end

  test "saturation keeps an image's alpha band" do
    source = Image.new!(8, 8, color: [200, 70, 40, 128])
    config = source |> Image.write!(:memory, suffix: ".png") |> png_origin() |> mount()
    [red, green, blue, alpha] = image("saturation=0.01", config) |> Image.get_pixel!(4, 4)

    assert alpha == 128
    assert abs(red - green) <= 2 and abs(green - blue) <= 2
  end

  test "progressive blur changes pixels without geometry and reaches both endpoints", %{
    config: config
  } do
    plain = image("", config)
    blurred = image("blur=4", config)
    progressive = image("progressive-blur=4,down,0.25,0.75", config)
    assert dimensions(progressive) == dimensions(plain)
    refute pixels(progressive) == pixels(plain)

    for x <- 0..46 do
      assert Image.get_pixel!(progressive, x, 0) == Image.get_pixel!(plain, x, 0)
      assert Image.get_pixel!(progressive, x, 70) == Image.get_pixel!(blurred, x, 70)
    end
  end

  test "groups override the fixed effect order", %{config: config} do
    options = ["w=23", "brightness=40", "contrast=1.8", "colorize=0.3,blue", "gradient=0.5,black"]
    forward = response(Enum.join(options, "/"), config)
    reverse = response(options |> Enum.reverse() |> Enum.join("/"), config)
    assert forward.status == 200
    assert forward.resp_body == reverse.resp_body
    assert etag(forward) == etag(reverse)

    fixed = image("brightness=40/contrast=1.8", config)
    separated = image("contrast=1.8/-/brightness=40", config)
    refute pixels(fixed) == pixels(separated)

    single = image("colorize=0.5,red/w=23", config)
    later = image("colorize=0.5,red/w=23/-/pad=0", config)
    assert pixels(single) == pixels(later)
    twice = image("colorize=0.5,red/w=23/-/colorize=0.5,red", config)
    refute pixels(single) == pixels(twice)
  end

  test "progressive blur follows resizing and fixed order, with explicit groups overriding it", %{
    config: config
  } do
    first = response("w=31/progressive-blur=3/blur=1", config)
    reordered = response("blur=1/progressive-blur=3/w=31", config)
    assert first.status == 200
    assert first.resp_body == reordered.resp_body
    assert etag(first) == etag(reordered)

    refute pixels(image("progressive-blur=3/-/blur=1", config)) ==
             pixels(image("blur=1/progressive-blur=3", config))

    resized = response("w=31", config)
    expected = image("progressive-blur=3", mount(png_origin(resized.resp_body)))
    assert pixels(image("w=31/progressive-blur=3", config)) == pixels(expected)
  end

  test "progressive blur directions, reversed stops, hard steps, and intermediate radii" do
    source =
      Image.new!(65, 65, color: :black)
      |> Image.Draw.rect!(30, 0, 5, 65, color: :white)
      |> Image.Draw.rect!(0, 0, 3, 65, color: :white)
      |> Image.Draw.rect!(62, 0, 3, 65, color: :white)

    config = mount(png_origin(Image.write!(source, :memory, suffix: ".png")))
    down = image("progressive-blur=8", config)
    half = image("blur=4", config)
    full = image("blur=8", config)

    assert Image.get_pixel!(down, 32, 0) == [255, 255, 255]
    assert Image.get_pixel!(down, 32, 32) == Image.get_pixel!(half, 32, 32)
    assert Image.get_pixel!(down, 32, 64) == Image.get_pixel!(full, 32, 64)

    assert pixels(image("progressive-blur=8,up", config)) ==
             pixels(image("progressive-blur=8,down,1,0", config))

    step = image("progressive-blur=8,down,0.5,0.5", config)
    assert Image.get_pixel!(step, 32, 31) == [255, 255, 255]
    assert Image.get_pixel!(step, 32, 32) == Image.get_pixel!(full, 32, 32)

    for {direction, sharp, blurred} <- [
          {"right", {0, 32}, {64, 32}},
          {"left", {64, 32}, {0, 32}},
          {"45", {64, 0}, {0, 64}}
        ] do
      output = image("progressive-blur=8,#{direction},0.2,0.8", config)
      {sx, sy} = sharp
      {bx, by} = blurred
      assert Image.get_pixel!(output, sx, sy) == Image.get_pixel!(source, sx, sy)
      assert Image.get_pixel!(output, bx, by) == Image.get_pixel!(full, bx, by)
      refute Image.get_pixel!(output, bx, by) == Image.get_pixel!(source, bx, by)
    end
  end

  # Large sigmas take libvips' approximate convolution.
  for effect <- ["progressive-blur=4", "progressive-blur=20", "blur=20"] do
    test "#{effect} filters premultiplied alpha without transparent color fringes" do
      source =
        Image.new!(33, 33, color: [255, 0, 0, 0], bands: 4)
        |> Image.Draw.rect!(12, 0, 9, 33, color: [0, 0, 255, 255])

      config = mount(png_origin(Image.write!(source, :memory, suffix: ".png")))
      output = image(unquote(effect), config)
      assert Image.has_alpha?(output)
      [red, green, blue, alpha] = Image.get_pixel!(output, 11, 32)
      assert red == 0 and green == 0
      assert blue > 240 and alpha > 0 and alpha < 255
    end
  end

  test "contrast spreads tones around the midtone and keeps it in place" do
    source =
      Image.new!(3, 1, color: [64, 64, 64])
      |> Image.Draw.rect!(1, 0, 1, 1, color: [128, 128, 128])
      |> Image.Draw.rect!(2, 0, 1, 1, color: [192, 192, 192])

    config = mount(png_origin(Image.write!(source, :memory, suffix: ".png")))
    output = image("contrast=1.5", config)

    assert Enum.map(0..2, &Image.get_pixel!(output, &1, 0)) == [
             [32, 32, 32],
             [128, 128, 128],
             [224, 224, 224]
           ]
  end

  test "pixelate averages premultiplied alpha without transparent colour bleed" do
    source =
      Image.new!(8, 8, color: [255, 0, 0, 0], bands: 4)
      |> Image.Draw.rect!(2, 0, 6, 8, color: [0, 0, 255, 255])

    config = mount(png_origin(Image.write!(source, :memory, suffix: ".png")))
    [red, green, blue, alpha] = image("pixelate=4", config) |> Image.get_pixel!(0, 0)

    assert {red, green, blue} == {0, 0, 255}
    assert_in_delta alpha, 128, 1
  end

  for effect <- [
        "blur=0.5",
        "blur=5",
        "blur=20",
        "sharpen=0.5",
        "pixelate=7",
        "progressive-blur=5,down,0,1",
        "w=31",
        "w=80/enlarge",
        "rotate=30"
      ],
      alpha <- [5, 20, 100] do
    test "#{effect} keeps the exact colour of a uniform image at alpha #{alpha}" do
      source = Image.new!(40, 40, color: [200, 120, 37, unquote(alpha)], bands: 4)
      config = mount(png_origin(Image.write!(source, :memory, suffix: ".png")))

      [red, green, blue, alpha] = Image.get_pixel!(image(unquote(effect), config), 20, 20)
      assert alpha == unquote(alpha)

      # Sharpening runs in LabS, and un-premultiplying at alpha 5 multiplies
      # that conversion's error by 51.
      tolerance = if unquote(effect) == "sharpen=0.5" and alpha == 5, do: 1, else: 0

      for {actual, expected} <- Enum.zip([red, green, blue], [200, 120, 37]) do
        assert_in_delta actual, expected, tolerance
      end
    end
  end

  for alpha <- [64, 128] do
    test "sharpen=1.5 leaves a uniform image at alpha #{alpha} unchanged" do
      source = Image.new!(40, 40, color: [200, 100, 50, unquote(alpha)], bands: 4)
      config = mount(png_origin(Image.write!(source, :memory, suffix: ".png")))

      assert Image.get_pixel!(image("sharpen=1.5", config), 20, 20) ==
               [200, 100, 50, unquote(alpha)]
    end
  end

  test "colour effects round to the nearest level" do
    source = Image.new!(40, 40, color: [200, 120, 37])
    config = mount(png_origin(Image.write!(source, :memory, suffix: ".png")))

    # 0.75 * [200, 120, 37] + 0.25 * [255, 0, 0] is [213.75, 90, 27.75].
    assert Image.get_pixel!(image("colorize=0.25,ff0000", config), 20, 20) == [214, 90, 28]
  end

  test "backgrounds and flattening round to the nearest level" do
    source = Image.new!(8, 8, color: [200, 120, 37, 100], bands: 4)
    config = mount(png_origin(Image.write!(source, :memory, suffix: ".png")))
    a = 100 / 255

    # Over white, [200, 120, 37] at alpha 100 is [233.43, 202.06, 169.51].
    flat = Enum.map([200, 120, 37], &round(&1 * a + 255 * (1 - a)))
    assert Image.get_pixel!(image("bg=fff", config), 4, 4) == flat

    # A translucent background goes under the image: 0.75 opacity stores 191.
    b = 191 / 255
    alpha = a + b * (1 - a)
    color = Enum.map([200, 120, 37], &round((&1 * a + 100 * b * (1 - a)) / alpha))

    assert Image.get_pixel!(image("bg=646464,0.75", config), 4, 4) ==
             color ++ [round(alpha * 255)]

    # JPEG output flattens onto white as `bg=fff` does.
    jpeg = fn options ->
      response = conn(:get, "/#{options}format=jpeg/src/image.png") |> ImagePipe.Plug.call(config)
      assert response.status == 200
      response.resp_body
    end

    assert jpeg.("") == jpeg.("bg=fff/")
  end

  test "blurs keep the exact colour of a uniform opaque 8-bit image" do
    source = Image.new!(64, 48, color: [200, 120, 37])
    config = mount(png_origin(Image.write!(source, :memory, suffix: ".png")))

    for sigma <- [0.75, 2.25, 3, 3.75, 4.5, 6] do
      assert Image.get_pixel!(image("blur=#{sigma}", config), 32, 24) == [200, 120, 37],
             "blur=#{sigma}"
    end

    progressive = image("progressive-blur=6,down,0,1", config)

    for y <- [4, 12, 20, 28, 36, 44] do
      assert Image.get_pixel!(progressive, 32, y) == [200, 120, 37], "row #{y}"
    end
  end

  test "progressive blur leaves semitransparent pixels before start unchanged" do
    body =
      Image.new!(9, 9, color: [200, 100, 50, 128], bands: 4)
      |> Image.write!(:memory, suffix: ".png")

    config = mount(png_origin(body))
    plain = image("", config)
    actual = image("progressive-blur=3,down,0.25,0.75", config)
    assert Image.get_pixel!(actual, 4, 0) == Image.get_pixel!(plain, 4, 0)
  end

  test "monochrome and duotone accept grayscale and bitonal input", %{config: config} do
    for first <- ["gray", "bitonal"],
        second <- ["monochrome=0.8,red", "duotone=1,123456,efab89"] do
      baseline = image(first, config)
      tinted = image("#{first}/#{second}", config)
      reordered = image("#{second}/#{first}", config)
      assert dimensions(tinted) == dimensions(baseline)
      assert VipsImage.bands(tinted) == 3
      assert length(Enum.uniq(Image.get_pixel!(tinted, 35, 50))) > 1
      assert pixels(tinted) == pixels(reordered)
      staged = image("#{first}/-/#{second}", config)
      assert pixels(tinted) == pixels(staged)
    end
  end

  test "tinting grayscale input preserves alpha" do
    body =
      Image.new!(13, 9, color: [200, 100, 50, 128], bands: 4)
      |> Image.write!(:memory, suffix: ".png")

    config = mount(png_origin(body))

    for first <- ["gray", "bitonal"],
        second <- ["monochrome=0.8,red", "duotone=1,123456,efab89"] do
      tinted = image("#{first}/#{second}", config)
      assert Image.has_alpha?(tinted)
      assert List.last(Image.get_pixel!(tinted, 5, 4)) == 128
      assert VipsImage.bands(tinted) == 4
    end
  end

  test "identity values disappear from response identity", %{config: config} do
    baseline = response("", config)

    for options <- [
          "sharpen=0/pixelate=1/brightness=0/contrast=1/saturation=1",
          "monochrome=0/duotone=0/colorize=0,red/gradient=0,blue",
          "sharpen=0.0/contrast=1.0/saturation=1.0/monochrome=0.0,fff",
          "progressive-blur=0,right,0.2,0.8"
        ] do
      actual = response(options, config)
      assert actual.status == 200
      assert actual.resp_body == baseline.resp_body
      assert etag(actual) == etag(baseline)
    end
  end

  test "color aliases and equivalent gradient directions share response identity", %{
    config: config
  } do
    for {a, b} <- [
          {"colorize=0.5,red", "colorize=0.50,ff0000"},
          {"gradient=0.5,black,right", "gradient=0.50,000,-90.0,0.0,1.0"},
          {"monochrome=1", "monochrome=1.0,b3b3b3"},
          {"progressive-blur=3,right", "progressive-blur=3.0,-90,0,1"},
          {"duotone=1", "duotone=1.0,black,white"},
          {"duotone=1,123456", "duotone=1,123456,ffffff"}
        ] do
      first = response(a, config)
      second = response(b, config)
      assert first.status == 200
      assert second.status == 200
      assert first.resp_body == second.resp_body
      assert etag(first) == etag(second)
    end
  end

  test "colorize controls alpha while gradient preserves it" do
    body =
      Image.new!(13, 9, color: [200, 100, 50, 128], bands: 4)
      |> Image.write!(:memory, suffix: ".png")

    config = mount(png_origin(body))
    opaque = image("colorize=0.5,black", config)
    preserved = image("colorize=0.5,black,keep-alpha", config)
    gradient = image("gradient=0.5,black", config)
    refute Image.has_alpha?(opaque)

    for output <- [preserved, gradient] do
      assert Image.has_alpha?(output)
      assert List.last(Image.get_pixel!(output, 5, 4)) == 128
    end

    assert pixels(image("colorize=0,black", config)) == pixels(image("", config))
  end

  test "opaque colorize flattens transparent pixels onto white first" do
    [green, black] =
      for hidden <- [[0, 255, 0, 0], [0, 0, 0, 0]] do
        Image.new!(40, 40, color: hidden, bands: 4)
        |> Image.Draw.rect!(10, 10, 20, 20, color: [200, 120, 37, 255])
        |> Image.write!(:memory, suffix: ".png")
        |> png_origin()
        |> mount()
        |> then(&image("colorize=0.5,ff0000", &1))
      end

    assert pixels(green) == pixels(black)

    for {channel, expected} <- Enum.zip(Image.get_pixel!(green, 2, 2), [255, 128, 128]) do
      assert_in_delta channel, expected, 1
    end
  end

  test "gradient direction, reversed ramps and hard stops reach API pixels" do
    body = Image.new!(11, 11, color: :white) |> Image.write!(:memory, suffix: ".png")
    config = mount(png_origin(body))
    down = image("gradient=1,black,down", config)
    right = image("gradient=1,black,right", config)
    reversed = image("gradient=1,black,down,1,0", config)
    step = image("gradient=1,black,down,0.5,0.5", config)
    assert Image.get_pixel!(down, 0, 0) == [255, 255, 255]
    assert Image.get_pixel!(down, 0, 10) == [0, 0, 0]
    assert Image.get_pixel!(right, 10, 0) == [0, 0, 0]
    assert Image.get_pixel!(reversed, 0, 0) == [0, 0, 0]
    assert Image.get_pixel!(reversed, 0, 10) == [255, 255, 255]
    assert Image.get_pixel!(step, 0, 4) == [255, 255, 255]
    assert Image.get_pixel!(step, 0, 5) == [0, 0, 0]
  end

  # out = src · (1 − m) + white · m, with m = 0.8 · y / 99 on a 100-row frame.
  test "a gradient blends 8-bit and 16-bit frames to within a level" do
    for {format, interpretation, top, white, options} <- [
          {:VIPS_FORMAT_UCHAR, :VIPS_INTERPRETATION_sRGB, [200, 120, 37], 255,
           "gradient=0.8,white,down"},
          {:VIPS_FORMAT_USHORT, :VIPS_INTERPRETATION_RGB16, [51_400, 30_840, 9509], 65_535,
           "gradient=0.8,white,down/hdr=preserve"}
        ] do
      {:ok, black} = Operation.black(3, 100, bands: 3)
      {:ok, flat} = Operation.linear(black, [1.0], Enum.map(top, &(&1 * 1.0)))
      {:ok, flat} = Operation.cast(flat, format)
      {:ok, flat} = Operation.copy(flat, interpretation: interpretation)
      {:ok, body} = Operation.pngsave_buffer(flat)

      blended = image(options, mount(png_origin(body)))
      assert VipsImage.format(blended) == format

      for y <- [0, 33, 50, 99] do
        m = 0.8 * y / 99

        for {channel, source} <- Enum.zip(Image.get_pixel!(blended, 1, y), top) do
          assert_in_delta channel, source * (1 - m) + white * m, 1, "#{options}, row #{y}"
        end
      end
    end
  end

  test "directional effects use the display frame for every EXIF orientation", %{body: body} do
    for orientation <- 1..8,
        options <- ["pixelate=7", "gradient=1,black,down", "progressive-blur=3,down"] do
      oriented = image(options, mount({OrientedFrameOrigin, {body, orientation}}))
      twin = image(options, mount({Orientation1TwinOrigin, {body, orientation}}))
      assert dimensions(oriented) == dimensions(twin)

      assert pixels(oriented) == pixels(twin), "#{options}, EXIF #{orientation}"
    end
  end

  test "gradient addresses the realized display dimensions after resizing", %{body: body} do
    for orientation <- 1..8 do
      config = mount({OrientedFrameOrigin, {body, orientation}})
      resized = response("w=31", config)
      assert resized.status == 200
      expected = image("gradient=0.8,red,right", mount(png_origin(resized.resp_body)))
      actual = image("w=31/gradient=0.8,red,right", config)
      assert dimensions(actual) == dimensions(expected)
      assert pixels(actual) == pixels(expected), "EXIF #{orientation}"
    end
  end

  test "effect size stays in physical pixels when DPR changes", %{config: config} do
    for effect <- ["sharpen=2", "pixelate=7", "gradient=0.5,red,right", "progressive-blur=3"] do
      assert pixels(image(effect, config)) == pixels(image("dpr=2/#{effect}", config))
    end
  end

  test "invalid effects reject before source fetch", %{config: config} do
    for options <- [
          "progressive-blur=-1",
          "progressive-blur=0,diagonal",
          "progressive-blur=2,down,0,1.1",
          "progressive-blur=2,,0,1",
          "progressive-blur=2,down,0,1,2",
          "sharpen=-1",
          "pixelate=0",
          "pixelate=1.5",
          "brightness=256",
          "contrast=0",
          "saturation=-1",
          "monochrome=1.1",
          "duotone=1,red,",
          "colorize=0.5",
          "colorize=0.5,red,true",
          "gradient=0,notacolor",
          "gradient=1,red,diagonal",
          "gradient=1,red,down,0,1.1"
        ] do
      assert response(options, config).status == 400, options
      refute_received :origin_fetch
    end
  end

  defp response(options, config) do
    path = [options, "format=png", "src/image.png"] |> Enum.reject(&(&1 == "")) |> Enum.join("/")
    conn(:get, "/" <> path) |> ImagePipe.Plug.call(config)
  end

  defp image(options, config) do
    response = response(options, config)
    assert response.status == 200, "#{options}: HTTP #{response.status}"
    Image.from_binary!(response.resp_body)
  end

  defp etag(response) do
    assert [etag] = get_resp_header(response, "etag")
    etag
  end

  defp dimensions(image), do: {Image.width(image), Image.height(image)}
  defp pixels(image), do: VipsImage.write_to_binary(image)

  defp mount(origin) do
    ImagePipe.Plug.init(
      allow_unsigned: true,
      sources: [
        path: [
          adapter: RootHTTPAdapter,
          match: :path,
          options: [
            root_url: "http://origin.test",
            byte_identity: :strong,
            req_options: [plug: origin]
          ]
        ]
      ],
      http_cache: :auto
    )
  end

  defp png_origin(body) do
    pid = self()

    fn conn ->
      send(pid, :origin_fetch)
      conn |> put_resp_content_type("image/png") |> send_resp(200, body)
    end
  end
end
