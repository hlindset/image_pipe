defmodule ImagePipe.API.ParserTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ImagePipe.API.Diagnostic
  alias ImagePipe.API.OptionSpec
  alias ImagePipe.API.Parser
  alias ImagePipe.API.Presets
  alias ImagePipe.Plan.Output.{AvifOptions, JpegOptions, PngOptions, WebpOptions}
  alias ImagePipe.Plan.Spec
  alias ImagePipe.Plan.Spec.Group
  alias ImagePipe.Plan.Spec.Issue
  alias ImagePipe.Plan.Spec.Output

  # `parse/2` consumes Task 4's lexed map directly — never a conn — so
  # tests build that map by hand instead of going through `Path.extract/2`.
  # Span *values* only matter for diagnostic assertions; success-path
  # assertions don't depend on them.
  defp seg(raw), do: {raw, {0, byte_size(raw)}}

  defp lexed(segments, source) do
    %{segments: Enum.map(segments, &seg/1), source: {:src, source, {0, byte_size(source)}}}
  end

  defp result_shape({:ok, spec}), do: {:ok, spec}
  defp result_shape({:error, _diagnostics}), do: :error

  defp ignores_option?({:ok, %Spec{ignored: ignored}}),
    do: Enum.any?(ignored, &(&1.reason == :inert_option and &1.severity == :warning))

  defp parse(segments, source \\ "images/cat.jpg", config \\ []) do
    Parser.parse(lexed(segments, source), mount(config))
  end

  # Presets and request defaults compile as `ImagePipe.config/1` compiles them.
  defp mount(options) do
    {presets, options} = Keyword.pop(options, :presets, %{})
    {defaults, options} = Keyword.pop(options, :request_defaults)
    {:ok, compiled} = Presets.compile(presets, defaults)

    ImagePipe.URL.config(options).options ++
      [presets: compiled.presets, request_defaults: compiled.request_defaults]
  end

  describe "worked examples [API §Examples]" do
    test "srcset workhorse: /w=800/src/images/cat.jpg" do
      assert {:ok, request} = parse(["w=800"])

      assert request == %Spec{
               groups: [
                 %Group{
                   resize: %{
                     w: 800,
                     h: :auto,
                     min_w: nil,
                     min_h: nil,
                     fit: :contain,
                     enlarge: false,
                     zoom: {1.0, 1.0},
                     kernel: :lanczos3
                   }
                 }
               ],
               output: %Output{terminal: :image, format: nil, quality: nil},
               expires: nil
             }
    end

    test "fill a box from a focal point, force webp" do
      assert {:ok, request} =
               parse(["fit=cover", "w=300", "h=400", "focus=0.25,0.75", "format=webp"])

      assert request == %Spec{
               groups: [
                 %Group{
                   resize: %{
                     w: 300,
                     h: 400,
                     min_w: nil,
                     min_h: nil,
                     fit: :cover,
                     enlarge: false,
                     zoom: {1.0, 1.0},
                     kernel: :lanczos3
                   },
                   guide: {:focus, 0.25, 0.75}
                 }
               ],
               output: %Output{terminal: :image, format: :webp, quality: nil},
               expires: nil
             }
    end

    test "explicit smart crop, then resize down" do
      assert {:ok, request} = parse(["crop=600,400", "anchor=smart", "w=300"])

      assert request == %Spec{
               groups: [
                 %Group{
                   crop: {{:px, 600}, {:px, 400}},
                   guide: {:anchor_smart},
                   resize: %{
                     w: 300,
                     h: :auto,
                     min_w: nil,
                     min_h: nil,
                     fit: :contain,
                     enlarge: false,
                     zoom: {1.0, 1.0},
                     kernel: :lanczos3
                   }
                 }
               ],
               output: %Output{terminal: :image, format: nil, quality: nil},
               expires: nil
             }
    end

    test "cheap trim: resize first, trim the small image" do
      assert {:ok, request} = parse(["w=500", "-", "trim=fff"])

      assert request == %Spec{
               groups: [
                 %Group{
                   resize: %{
                     w: 500,
                     h: :auto,
                     min_w: nil,
                     min_h: nil,
                     fit: :contain,
                     enlarge: false,
                     zoom: {1.0, 1.0},
                     kernel: :lanczos3
                   }
                 },
                 %Group{trim: {{255, 255, 255}, 10}}
               ],
               output: %Output{terminal: :image, format: nil, quality: nil},
               expires: nil
             }
    end

    test "a zero region origin in pct is the same as in px" do
      assert parse(["region=0pct,0pct,10,10"]) == parse(["region=0,0,10,10"])
      assert parse(["region=0pct,5,10,10"]) == parse(["region=0,5,10,10"])
    end

    test "trim=color defaults its tolerance to 10, canonically equal to explicit ,10" do
      assert {:ok, defaulted} = parse(["trim=fff"])
      assert {:ok, explicit} = parse(["trim=fff,10"])

      assert [%Group{trim: {{255, 255, 255}, 10}}] = defaulted.groups
      # Same canonical request as the explicit spelling -> same cache key/ETag.
      assert defaulted == explicit
      # A different tolerance must NOT collapse onto the default.
      assert {:ok, other} = parse(["trim=fff,5"])
      refute defaulted == other
    end

    test "relative crop with explicit units" do
      assert {:ok, request} = parse(["crop=80pct,60pct"])

      assert request == %Spec{
               groups: [
                 %Group{
                   crop: {{:pct, 80}, {:pct, 60}},
                   guide: {:anchor, :center}
                 }
               ],
               output: %Output{terminal: :image, format: nil, quality: nil},
               expires: nil
             }
    end

    test "blurhash placeholder terminal (no format/quality)" do
      assert {:ok, request} = parse(["w=32", "output=blurhash"])

      assert request == %Spec{
               groups: [
                 %Group{
                   resize: %{
                     w: 32,
                     h: :auto,
                     min_w: nil,
                     min_h: nil,
                     fit: :contain,
                     enlarge: false,
                     zoom: {1.0, 1.0},
                     kernel: :lanczos3
                   }
                 }
               ],
               output: %Output{terminal: :blurhash, format: nil, quality: nil},
               expires: nil
             }
    end
  end

  describe "happy path per option" do
    test "dpr is group-scoped and does not require resize intent" do
      assert {:ok, %Spec{groups: [%Group{dpr: 2.0, resize: nil}]}} = parse(["dpr=2"])
    end

    test "w alone builds a resize with h defaulted to auto" do
      assert {:ok, %Spec{groups: [%Group{resize: %{w: 800, h: :auto}}]}} = parse(["w=800"])
    end

    test "h alone builds a resize with w defaulted to auto" do
      assert {:ok, %Spec{groups: [%Group{resize: %{w: :auto, h: 600}}]}} = parse(["h=600"])
    end

    test "fit with a resize intent" do
      assert {:ok, %Spec{groups: [%Group{resize: %{fit: :stretch}}]}} =
               parse(["w=800", "fit=stretch"])
    end

    test "enlarge with a resize intent" do
      assert {:ok, %Spec{groups: [%Group{resize: %{enlarge: true}}]}} =
               parse(["w=800", "enlarge"])
    end

    test "kernel with a resize intent" do
      for kernel <- ~w(nearest linear cubic mitchell lanczos2 lanczos3 mks2013 mks2021) do
        expected = String.to_existing_atom(kernel)

        assert {:ok, %Spec{groups: [%Group{resize: %{kernel: ^expected}}]}} =
                 parse(["w=800", "kernel=" <> kernel])
      end
    end

    test "resize defaults to the lanczos3 kernel" do
      assert {:ok, %Spec{groups: [%Group{resize: %{kernel: :lanczos3}}]}} = parse(["w=800"])
    end

    test "an unknown kernel is invalid" do
      assert {:error, {:invalid_request, [%Diagnostic{message: message}]}} =
               parse(["w=800", "kernel=bilinear"])

      assert message =~ "nearest"
    end

    test "kernel without a resize intent is inert" do
      assert ignores_option?(parse(["blur=2", "kernel=nearest"]))
    end

    test "minimum dimensions create resize intent without w or h" do
      assert {:ok,
              %Spec{
                groups: [
                  %Group{resize: %{w: :auto, h: :auto, min_w: 320, min_h: 240}}
                ]
              }} = parse(["min-w=320", "min-h=240"])
    end

    test "zoom scalar and pair values are canonical resize data" do
      assert {:ok, %Spec{groups: [%Group{resize: %{zoom: {2.0, 2.0}}}]}} =
               parse(["w=800", "zoom=2"])

      assert {:ok, %Spec{groups: [%Group{resize: %{zoom: {1.25, 0.75}}}]}} =
               parse(["min-w=320", "zoom=1.25,0.75"])
    end

    test "box and ratio canvas carry placement while resize keeps raw dimensions" do
      assert {:ok,
              %Spec{
                groups: [
                  %Group{
                    resize: %{w: 300, h: 200},
                    canvas: %{
                      mode: :box,
                      at: :center,
                      offset: {{:px, 0}, {:px, 0}}
                    }
                  }
                ]
              }} = parse(["w=300", "h=200", "extend"])

      assert {:ok,
              %Spec{
                groups: [
                  %Group{
                    resize: %{w: 300, h: 200},
                    canvas: %{
                      mode: :ratio,
                      at: :bottom_right,
                      offset: {{:px, 10.0}, {:pct, -20.0}}
                    }
                  }
                ]
              }} =
               parse([
                 "w=300",
                 "h=200",
                 "extend-ratio",
                 "extend-at=bottom-right",
                 "extend-offset=10,-20pct"
               ])
    end

    test "unit zoom without resize intent canonicalizes away" do
      assert parse(["zoom=1"]) == parse([])
      assert parse(["zoom=1,1"]) == parse([])
    end

    test "crop alone defaults its guide to anchor=center" do
      assert {:ok,
              %Spec{
                groups: [%Group{crop: {{:px, 600}, {:px, 400}}, guide: {:anchor, :center}}]
              }} =
               parse(["crop=600,400"])
    end

    test "crop ratio and enlargement are canonical crop data" do
      assert {:ok,
              %Spec{
                groups: [
                  %Group{
                    crop_ratio: {:ratio, 3, 2},
                    crop_ratio_enlarge: true
                  }
                ]
              }} = parse(["crop=600,400", "crop-ratio=3:2", "crop-ratio-enlarge"])
    end

    test "region needs no guide" do
      assert {:ok,
              %Spec{
                groups: [%Group{region: {{:px, 0}, {:px, 0}, {:px, 600}, {:px, 400}}, guide: nil}]
              }} =
               parse(["region=0,0,600,400"])
    end

    test "anchor with a crop consumer" do
      assert {:ok, %Spec{groups: [%Group{guide: {:anchor, :top_left}}]}} =
               parse(["crop=600,400", "anchor=top-left"])
    end

    test "anchor offset is separate canonical guide placement data" do
      assert {:ok,
              %Spec{
                groups: [
                  %Group{
                    guide: {:anchor, :top_left},
                    anchor_offset: {{:px, -10.0}, {:pct, 20.0}}
                  }
                ]
              }} = parse(["crop=600,400", "anchor=top-left", "anchor-offset=-10,20pct"])
    end

    test "focus with a cover-fit resize consumer" do
      assert {:ok, %Spec{groups: [%Group{guide: {:focus, 0.1, 0.2}}]}} =
               parse(["w=300", "fit=cover", "focus=0.1,0.2"])
    end

    test "detection guides carry canonical class selection and sparse weights" do
      assert {:ok, %Spec{groups: [%Group{guide: {:detect, {:all, %{}}}}]}} =
               parse(["crop=600,400", "detect=all"])

      assert {:ok,
              %Spec{
                groups: [
                  %Group{guide: {:detect, {["car", "face"], %{"face" => 3.0}}}}
                ]
              }} = parse(["crop=600,400", "detect=face:3,car"])

      assert {:ok, %Spec{groups: [%Group{guide: {:detect, {:all, %{"face" => 3.0}}}}]}} =
               parse(["w=300", "fit=cover", "detect=all:1,face:3"])

      # One weight for every class scales every region the same, so it cancels.
      guide = fn detect ->
        {:ok, %Spec{groups: [%Group{guide: guide}]}} = parse(["crop=600,400", detect])
        guide
      end

      assert guide.("detect=all:3") == {:detect, {:all, %{}}}
      assert guide.("detect=all:3,face:1") == {:detect, {:all, %{:default => 3.0, "face" => 1.0}}}
    end

    test "smart-face is explicit face-assisted attention" do
      assert {:ok, %Spec{groups: [%Group{guide: {:smart, :face_assist}}]}} =
               parse(["crop=600,400", "anchor=smart-face"])
    end

    test "blur with a non-zero sigma" do
      assert {:ok, %Spec{groups: [%Group{blur: 3.0}]}} = parse(["blur=3"])
    end

    test "retained effects assemble complete canonical group data" do
      assert {:ok,
              %Spec{
                groups: [
                  %Group{
                    sharpen: 1.5,
                    pixelate: 8,
                    monochrome: %{intensity: 0.5, color: {179, 179, 179}},
                    duotone: %{
                      intensity: 1.0,
                      shadow: {17, 34, 51},
                      highlight: {255, 238, 204}
                    },
                    brightness: -20,
                    contrast: 1.25,
                    saturation: 0.75,
                    colorize: %{opacity: 0.5, color: {255, 0, 0}, keep_alpha: true},
                    gradient: %{
                      opacity: 1.0,
                      color: {0, 0, 255},
                      angle: 90.0,
                      start: 0.25,
                      stop: 0.75
                    }
                  }
                ]
              }} =
               parse([
                 "sharpen=1.5",
                 "pixelate=8",
                 "monochrome=0.5",
                 "duotone=1,112233,ffeecc",
                 "brightness=-20",
                 "contrast=1.25",
                 "saturation=0.75",
                 "colorize=0.5,red,keep-alpha",
                 "gradient=1,blue,left,0.25,0.75"
               ])
    end

    test "effect identity values canonicalize away" do
      identities = [
        "sharpen=0",
        "pixelate=1",
        "monochrome=0,red",
        "duotone=0,black,white",
        "brightness=0",
        "contrast=1",
        "saturation=1.0",
        "colorize=0,red,keep-alpha",
        "gradient=0,blue,left,0.25,0.75"
      ]

      assert parse(identities) === parse([])
    end

    test "trim=auto" do
      assert {:ok, %Spec{groups: [%Group{trim: :auto}]}} = parse(["trim=auto"])
    end

    test "trim symmetry is canonical group data" do
      assert {:ok, %Spec{groups: [%Group{trim_symmetry: :both}]}} =
               parse(["trim=auto", "trim-symmetry=hv"])
    end

    test "false crop ratio enlargement canonicalizes away" do
      assert parse(["crop-ratio-enlarge=false"]) == parse([])

      assert parse(["crop=600,400", "crop-ratio=3:2", "crop-ratio-enlarge=false"]) ==
               parse(["crop=600,400", "crop-ratio=3:2"])
    end

    test "disabled canvas flags canonicalize away" do
      assert parse(["extend=false"]) == parse([])
      assert parse(["extend-ratio=false"]) == parse([])
      assert parse(["extend=false", "extend-ratio=false"]) == parse([])
    end

    test "pad shorthand" do
      assert {:ok, %Spec{groups: [%Group{pad: {10, 20, 10, 20}}]}} = parse(["pad=10,20"])
    end

    test "bg with alpha" do
      assert {:ok, %Spec{groups: [%Group{bg: {255, 255, 255, 0.5}}]}} =
               parse(["bg=fff,0.5"])
    end

    test "output=image is the identity default, stated explicitly" do
      assert {:ok, %Spec{output: %Output{terminal: :image}}} = parse(["output=image"])
    end

    test "info terminal carries delivery and storage controls as typed request data" do
      assert {:ok,
              %Spec{
                output: %Output{terminal: :info},
                filename: "Card_v2.small-1",
                attachment?: true,
                cachebuster: "deploy_42",
                expires: 1_999_999_999,
                debug?: true
              }} =
               parse([
                 "output=info",
                 "filename=Card_v2.small-1",
                 "attachment",
                 "cb=deploy_42",
                 "expires=1999999999",
                 "debug"
               ])
    end

    test "attachment=false canonicalizes to the request default" do
      assert parse(["attachment=false"]) == parse([])
    end

    test "transient marks a response the server doesn't keep" do
      assert {:ok, %Spec{transient?: true}} = parse(["transient"])
      assert {:ok, %Spec{transient?: false}} = parse([])
      assert parse(["transient=false"]) == parse([])
      assert parse(["w=100", "transient"]) == parse(["transient", "w=100"])

      assert {:error, {:invalid_request, [%{reason: :invalid_flag}]}} =
               parse(["transient=yes"])
    end

    test "priority lowers the request's processing priority" do
      assert {:ok, %Spec{priority: :low}} = parse(["priority=low"])
      assert {:ok, %Spec{priority: :normal}} = parse([])
      assert parse(["priority=normal"]) == parse([])

      assert {:error, {:invalid_request, [%{reason: :invalid_priority}]}} =
               parse(["priority=high"])
    end

    test "format alone (negotiated output)" do
      assert {:ok, %Spec{output: %Output{format: :avif}}} = parse(["format=avif"])
    end

    test "q alone" do
      assert {:ok, %Spec{output: %Output{quality: 80}}} = parse(["q=80"])
    end

    test "metadata, color profile, and HDR policies stay sparse and typed" do
      assert {:ok,
              %Spec{
                output: %Output{
                  metadata: :copyright,
                  color_profile: {:convert, :display_p3},
                  hdr: :preserve
                }
              }} = parse(["meta=copyright", "profile=display-p3", "hdr=preserve"])

      assert {:ok,
              %Spec{
                output: %Output{
                  metadata: :strip,
                  color_profile: :preserve_source,
                  hdr: :tone_map
                }
              }} = parse(["meta=strip", "profile=preserve", "hdr=tonemap"])
    end

    test "explicit metadata, color profile, and HDR policies override a preset layer" do
      config = [presets: %{"print" => "meta=keep/profile=adobe-rgb/hdr=preserve"}]

      assert {:ok,
              %Spec{
                output: %Output{
                  metadata: :copyright,
                  color_profile: {:convert, :srgb},
                  hdr: :tone_map
                }
              }} =
               parse(
                 ["preset=print", "meta=copyright", "profile=srgb", "hdr=tonemap"],
                 "images/cat.jpg",
                 config
               )
    end

    test "output policy stays sparse and typed" do
      options = [
        "format-q=webp:70,avif:60",
        "autoquality=78",
        "max-bytes=12000",
        "dpi=300",
        "jpeg-options=progressive,quant-table:3",
        "png-options=palette:false,filter:paeth",
        "webp-options=near-lossless,effort:6",
        "avif-options=subsample:on,effort:9"
      ]

      assert {:ok,
              %Spec{
                output: %Output{
                  format_qualities: %{
                    webp: {:quality, 70},
                    avif: {:quality, 60}
                  },
                  autoquality: 78.0,
                  max_bytes: 12_000,
                  dpi: 300,
                  encoder_options: %{
                    jpeg: %JpegOptions{interlace: true, quant_table: 3},
                    png: %PngOptions{palette: false, filter: :paeth},
                    webp: %WebpOptions{near_lossless: true, effort: 6},
                    avif: %AvifOptions{subsample_mode: :on, effort: 9}
                  }
                }
              }} = parse(options)
    end

    test "q retains precedence intent beside format qualities" do
      assert {:ok,
              %Spec{
                output: %Output{quality: 80, format_qualities: %{webp: {:quality, 70}}}
              }} =
               parse(["q=80", "format-q=webp:70"])
    end

    test "q may explicitly disable inherited autoquality" do
      assert {:ok, %Spec{output: %Output{quality: 80, autoquality: false}}} =
               parse(["q=80", "autoquality=false"])
    end

    test "expires as a gate field" do
      assert {:ok, %Spec{expires: 1_999_999_999}} = parse(["expires=1999999999"])
    end

    test "an overridden-away preset is grammar-validated but never reaches the canonical request" do
      config = [presets: %{"card" => "w=999"}]

      assert {:ok, with_preset} = parse(["preset=card", "w=800"], "images/cat.jpg", config)
      assert {:ok, without_preset} = parse(["w=800"])
      assert with_preset == without_preset
    end

    test "an invalid preset name is still a 400" do
      assert {:error, {:invalid_request, diagnostics}} = parse(["preset=bad!name", "w=800"])
      assert Enum.any?(diagnostics, &(&1.reason == :invalid_preset_name))
    end
  end

  describe "400s: unknown key / invalid value" do
    test "unknown key" do
      assert {:error, {:invalid_request, diagnostics}} = parse(["bogus=10"])
      assert Enum.any?(diagnostics, &(&1.reason == :unknown_option))
    end

    test "invalid value for a known key" do
      assert {:error, {:invalid_request, diagnostics}} = parse(["w=notanumber"])
      assert Enum.any?(diagnostics, &(&1.reason == :invalid_dimension))
    end

    test "presentation and storage tokens reject empty or non-ASCII-safe values" do
      for {segment, reason} <- [
            {"filename=", :invalid_filename},
            {"filename=cat photo", :invalid_filename},
            {"filename=café", :invalid_filename},
            {"cb=", :invalid_cachebuster},
            {"cb=release/42", :invalid_cachebuster},
            {"cb=release%2042", :invalid_cachebuster}
          ] do
        assert {:error, {:invalid_request, diagnostics}} = parse([segment])
        assert Enum.any?(diagnostics, &(&1.reason == reason))
      end
    end

    test "invalid dpr, zoom, and minimum dimensions report their option errors" do
      for {segment, reason} <- [
            {"dpr=0", :invalid_dpr},
            {"zoom=0", :invalid_zoom},
            {"min-w=auto", :invalid_min_dimension},
            {"min-h=0", :invalid_min_dimension}
          ] do
        assert {:error, {:invalid_request, diagnostics}} = parse([segment])
        assert Enum.any?(diagnostics, &(&1.reason == reason))
      end
    end

    test "malformed crop ratio and trim symmetry fail at the request boundary" do
      huge_ratio = String.duplicate("9", 400)

      for {segment, reason} <- [
            {"crop-ratio=1:0", :invalid_crop_ratio},
            {"crop-ratio=1e2", :invalid_crop_ratio},
            {"crop-ratio=#{huge_ratio}:1", :invalid_crop_ratio},
            {"crop-ratio=1:#{huge_ratio}", :invalid_crop_ratio},
            {"trim-symmetry=vh", :invalid_trim_symmetry}
          ] do
        assert {:error, {:invalid_request, diagnostics}} = parse([segment])
        assert Enum.any?(diagnostics, &(&1.reason == reason))
      end
    end

    test "malformed placement options fail at the request boundary" do
      huge = String.duplicate("9", 400)

      for {segment, reason} <- [
            {"anchor-offset=10", :invalid_offset},
            {"anchor-offset=#{huge},0", :invalid_offset},
            {"extend-offset=10,20,30", :invalid_offset},
            {"extend-at=smart", :invalid_anchor},
            {"extend-at=smart-face", :invalid_anchor}
          ] do
        assert {:error, {:invalid_request, diagnostics}} = parse([segment])
        assert Enum.any?(diagnostics, &(&1.reason == reason))
      end
    end

    test "malformed detection values fail at the request boundary" do
      for value <- ["face,face:2", "face:0", "face:1000000.1", "traffic light", "face:"] do
        assert {:error, {:invalid_request, diagnostics}} =
                 parse(["crop=600,400", "detect=#{value}"])

        assert Enum.any?(diagnostics, &(&1.reason == :invalid_detect))
      end
    end

    test "malformed retained effects fail at the request boundary" do
      for {segment, reason} <- [
            {"sharpen=-1", :invalid_sharpen},
            {"pixelate=0", :invalid_pixelate},
            {"monochrome=0.5,red,blue", :invalid_monochrome},
            {"duotone=0.5,black,", :invalid_duotone},
            {"brightness=1.5", :invalid_brightness},
            {"contrast=0", :invalid_contrast},
            {"saturation=-1", :invalid_saturation},
            {"colorize=0.5", :invalid_colorize},
            {"gradient=1,red,sideways", :invalid_gradient}
          ] do
        assert {:error, {:invalid_request, diagnostics}} = parse([segment])
        assert Enum.any?(diagnostics, &(&1.reason == reason))
      end
    end

    test "pixel and percent offsets reject values beyond their numeric bounds" do
      large = "1" <> String.duplicate("0", 200)

      for options <- [
            ["crop=10,10", "anchor=left", "anchor-offset=#{large},0", "dpr=#{large}"],
            ["w=10", "h=10", "extend", "extend-offset=#{large},0", "dpr=#{large}"]
          ] do
        assert {:error, {:invalid_request, diagnostics}} = parse(options)
        assert Enum.any?(diagnostics, &(&1.reason == :invalid_offset))
      end

      assert {:error, {:invalid_request, _diagnostics}} =
               parse([
                 "crop=10,10",
                 "anchor=left",
                 "anchor-offset=#{large}pct,0",
                 "dpr=#{large}"
               ])
    end

    test "key=true is a specific error, not a generic invalid value" do
      assert {:error, {:invalid_request, diagnostics}} = parse(["w=800", "enlarge=true"])
      assert Enum.any?(diagnostics, &(&1.reason == :true_spelled_bare))
    end

    test "errors accumulate across independent violations" do
      assert {:error, {:invalid_request, diagnostics}} = parse(["bogus=10", "w=notanumber"])
      reasons = Enum.map(diagnostics, & &1.reason)
      assert :unknown_option in reasons
      assert :invalid_dimension in reasons
    end
  end

  describe "400s: duplicates [API §Scoping and duplicates]" do
    test "group-scoped key twice in a group" do
      assert {:error, {:invalid_request, diagnostics}} = parse(["w=800", "w=900"])
      assert Enum.any?(diagnostics, &(&1.reason == :duplicate_option))
    end

    test "duplicate diagnostic carries every participating span" do
      assert {:error, {:invalid_request, diagnostics}} = parse(["w=800", "w=900"])

      assert %{reason: :duplicate_option, spans: spans} =
               Enum.find(diagnostics, &(&1.reason == :duplicate_option))

      assert length(spans) == 2
    end

    test "request-scoped key twice anywhere in the URL" do
      assert {:error, {:invalid_request, diagnostics}} =
               parse(["format=webp", "w=800", "-", "format=avif"])

      assert Enum.any?(diagnostics, &(&1.reason == :duplicate_option))
    end

    test "delivery and storage controls are request-scoped across groups" do
      for {first, second} <- [
            {"filename=first", "filename=second"},
            {"attachment", "attachment=false"},
            {"cb=first", "cb=second"}
          ] do
        assert {:error, {:invalid_request, diagnostics}} =
                 parse([first, "w=800", "-", second])

        assert Enum.any?(diagnostics, &(&1.reason == :duplicate_option))
      end
    end

    test "the same key in different groups is not a duplicate" do
      assert {:ok, _request} = parse(["w=800", "-", "w=400"])
    end
  end

  describe "400s: Tier-3 mutually exclusive pairs" do
    test "focus and anchor in the same group" do
      assert {:error, {:invalid_request, diagnostics}} =
               parse(["crop=600,400", "anchor=center", "focus=0.5,0.5"])

      assert Enum.any?(diagnostics, &(&1.reason == :mutually_exclusive_options))
    end

    test "detect conflicts with anchor and focus" do
      for alternative <- ["anchor=center", "focus=0.5,0.5"] do
        assert {:error, {:invalid_request, diagnostics}} =
                 parse(["crop=600,400", "detect=face", alternative])

        assert Enum.any?(diagnostics, &(&1.reason == :mutually_exclusive_options))
      end
    end

    test "crop and region in the same group" do
      assert {:error, {:invalid_request, diagnostics}} =
               parse(["crop=600,400", "region=0,0,600,400"])

      assert Enum.any?(diagnostics, &(&1.reason == :mutually_exclusive_options))
    end

    test "enabled box and ratio canvas are mutually exclusive" do
      assert {:error, {:invalid_request, diagnostics}} =
               parse(["w=300", "h=200", "extend", "extend-ratio"])

      assert Enum.any?(diagnostics, &(&1.reason == :mutually_exclusive_options))

      assert {:ok, %Spec{groups: [%Group{canvas: %{mode: :box}}]}} =
               parse(["w=300", "h=200", "extend", "extend-ratio=false"])
    end
  end

  describe "Tier-2 inertness (locked probe decisions)" do
    test "an inert option is dropped from the request and reported" do
      assert {:ok, request} = parse(["w=800", "anchor=center"])
      assert {:ok, clean} = parse(["w=800"])
      assert %{request | ignored: []} == clean

      assert [
               %Issue{
                 reason: :inert_option,
                 severity: :warning,
                 locations: [{:group, 0, :anchor}]
               }
             ] =
               request.ignored
    end

    test "dropping an inert option drops the options that depended on it" do
      assert {:ok, %Spec{ignored: ignored} = request} =
               parse(["w=800", "crop-ratio=3:2", "crop-ratio-enlarge"])

      assert %{request | ignored: []} == elem(parse(["w=800"]), 1)

      assert Enum.flat_map(ignored, & &1.locations) |> Enum.sort() ==
               [{:group, 0, :crop_ratio}, {:group, 0, :crop_ratio_enlarge}]
    end

    test "a full-frame crop is reported with the options it alone made useful" do
      assert {:ok, %Spec{ignored: ignored}} =
               parse(["w=10", "crop=100pct,100pct", "anchor=top-left"])

      assert [
               %Issue{
                 reason: :inert_option,
                 severity: :warning,
                 locations: [{:group, 0, :crop}],
                 detail: :full_frame
               },
               %Issue{
                 reason: :inert_option,
                 severity: :warning,
                 locations: [{:group, 0, :anchor}],
                 detail: {:requires, :guide}
               }
             ] = ignored
    end

    test "a full-frame region is reported" do
      assert {:ok, %Spec{ignored: [issue]}} = parse(["region=0,0,100pct,100pct"])
      assert %Issue{locations: [{:group, 0, :region}], detail: :full_frame} = issue
    end

    test "an inherited full-frame crop is dropped without a report" do
      config = [presets: %{"full" => "crop=100pct,100pct/anchor=top-left"}]
      assert {:ok, %Spec{ignored: []}} = parse(["preset=full"], "images/cat.jpg", config)
    end

    test "an error response says a full-frame crop covers the whole frame" do
      assert {:error, {:invalid_request, diagnostics}} =
               parse(["nope=1", "crop=100pct,100pct"])

      assert "ignored: crop covers the whole frame" in Enum.map(diagnostics, & &1.message)
    end

    test "a group left empty by dropped options adds no group" do
      assert {:ok, %Spec{groups: [_group], ignored: [_issue]}} =
               parse(["w=800", "-", "fit=cover"])
    end

    test "inherited inert options are dropped without a report" do
      config = [request_defaults: "jpeg-options=progressive", presets: %{"cover" => "fit=cover"}]

      assert {:ok, %Spec{ignored: []} = request} =
               parse(["preset=cover", "format=webp", "blur=2"], "images/cat.jpg", config)

      assert request == elem(parse(["format=webp", "blur=2"]), 1)
    end

    test "an inert issue reports only the locations the URL wrote" do
      assert {:ok, %Spec{ignored: [issue]} = request} =
               parse(["w=auto"], "images/cat.jpg", request_defaults: "h=auto")

      assert issue.locations == [{:group, 0, :width}]
      assert Parser.ignored_keys(request) == ["w"]
    end

    test "a malformed prerequisite still suppresses inertness after other options drop" do
      assert {:error, {:invalid_request, diagnostics}} =
               parse(["w=invalid", "fit=cover", "-", "enlarge"])

      inert = Enum.filter(diagnostics, &(&1.reason == :inert_option))
      assert [%Diagnostic{message: message}] = inert
      assert message =~ "enlarge"
    end

    test "an error response also lists the URL's inert options" do
      assert {:error, {:invalid_request, diagnostics}} =
               parse(["crop=600,400", "anchor=top", "focus=0.5,0.5", "trim-symmetry=h"])

      reasons = Enum.map(diagnostics, & &1.reason)
      assert :mutually_exclusive_options in reasons
      assert :inert_option in reasons

      for %Diagnostic{reason: reason, message: message} <- diagnostics do
        assert String.starts_with?(message, "ignored: ") == (reason == :inert_option)
      end
    end

    test "fit without a resize intent is inert" do
      assert ignores_option?(parse(["fit=cover"]))
    end

    test "enlarge without a resize intent is inert" do
      assert ignores_option?(parse(["enlarge"]))
    end

    test "non-unit zoom without a resize intent is inert" do
      assert ignores_option?(parse(["zoom=1,2"]))
    end

    test "minimum dimensions satisfy fit and enlarge resize intent" do
      assert {:ok, %Spec{groups: [%Group{resize: %{fit: :cover, enlarge: true}}]}} =
               parse(["min-w=320", "fit=cover", "enlarge"])
    end

    test "crop ratio without crop is inert" do
      assert ignores_option?(parse(["crop-ratio=3:2"]))
    end

    test "true crop ratio enlargement without crop ratio is inert" do
      assert ignores_option?(parse(["crop=600,400", "crop-ratio-enlarge"]))
    end

    test "encoder options for another format name the format they need" do
      assert {:ok, %Spec{ignored: [issue]}} = parse(["format=webp", "jpeg-options=progressive"])
      assert issue.detail == {:requires, {:format, :jpeg}}
    end

    test "trim symmetry without trim is inert" do
      assert ignores_option?(parse(["trim-symmetry=h"]))
    end

    test "enabled canvas requires concrete w and h" do
      for options <- [
            ["extend"],
            ["w=300", "extend"],
            ["w=300", "h=auto", "extend"],
            ["h=200", "extend-ratio"]
          ] do
        assert ignores_option?(parse(options))
      end
    end

    test "canvas placement requires an enabled canvas" do
      for options <- [
            ["extend-at=top-left"],
            ["extend-offset=10,20"],
            ["extend=false", "extend-at=top-left"],
            ["extend-ratio=false", "extend-offset=10,20"]
          ] do
        assert ignores_option?(parse(options))
      end
    end

    test "anchor offset requires an explicit non-smart anchor" do
      for options <- [
            ["crop=600,400", "anchor-offset=10,20"],
            ["crop=600,400", "anchor=smart", "anchor-offset=10,20"],
            ["crop=600,400", "anchor=smart-face", "anchor-offset=10,20"]
          ] do
        assert ignores_option?(parse(options))
      end
    end

    test "a lone auto dimension is inert" do
      assert ignores_option?(parse(["w=auto"]))
    end

    test "a doubled auto dimension is inert" do
      assert ignores_option?(parse(["w=auto", "h=auto"]))
    end

    test "anchor without a consumer is inert" do
      assert ignores_option?(parse(["anchor=center"]))
    end

    test "focus without a consumer is inert" do
      assert ignores_option?(parse(["focus=0.5,0.5"]))
    end

    test "detect without a consumer is inert" do
      assert ignores_option?(parse(["detect=face"]))
    end

    test "anchor with a contain-fit resize is still inert (not a guide consumer)" do
      assert ignores_option?(parse(["w=800", "anchor=center"]))
    end

    test "fit=auto with both w and h counts as a guide consumer" do
      assert {:ok, %Spec{groups: [%Group{guide: {:anchor, :top}}]}} =
               parse(["w=800", "h=600", "fit=auto", "anchor=top"])
    end

    test "fit=auto without both w and h resizes as contain, so a guide is inert" do
      for size <- [["w=800"], ["h=600"], ["w=800", "min-h=600"]],
          guide <- ["anchor=top", "focus=0.5,0.5", "detect=face"] do
        assert ignores_option?(parse(size ++ ["fit=auto", guide])), inspect({size, guide})
      end

      assert {:ok, %Spec{groups: [%Group{guide: nil}]}} = parse(["w=800", "fit=auto"])
    end

    test "non-image outputs accept image-only output options" do
      for terminal <- ~w(blurhash lqip-css info),
          option <-
            ~w(format=webp q=80 format-q=avif:60,webp:70 meta=strip dpi=300 profile=preserve
               hdr=tonemap autoquality max-bytes=12000 jpeg-options=progressive,quant-table:3
               png-options=palette,filter:paeth webp-options=near-lossless,effort:6
               avif-options=subsample:on,effort:6) do
        assert {:ok, _request} = parse(["output=" <> terminal, option]), "#{terminal} #{option}"
      end
    end

    test "non-image outputs still reject image-only output conflicts" do
      for terminal <- ~w(blurhash lqip-css info) do
        assert {:error, {:invalid_request, diagnostics}} =
                 parse(["output=" <> terminal, "q=80", "autoquality"])

        assert Enum.any?(diagnostics, &(&1.reason == :mutually_exclusive_options))

        assert ignores_option?(
                 parse(["output=" <> terminal, "format=webp", "jpeg-options=progressive"])
               )
      end
    end

    test "info accepts the groups and orientation of the matching image request" do
      for segments <- [["w=600", "crop=200,100"], ["rotate=90", "-", "pad=10"], ["orient=none"]] do
        assert {:ok, image} = parse(segments)
        assert {:ok, info} = parse(segments ++ ["output=info"])
        assert {info.groups, info.orient} == {image.groups, image.orient}
      end
    end

    test "info placeholder flags canonicalize into the output" do
      assert {:ok,
              %Spec{output: %Output{terminal: :info, placeholders: [:blurhash, :lqip_css]}} =
                request} = parse(["output=info,lqip-css,blurhash"])

      assert {:ok, ^request} = parse(["output=info,blurhash,lqip-css"])

      assert {:ok, %Spec{output: %Output{terminal: :info, placeholders: []}}} =
               parse(["output=info"])
    end

    test "info accepts a page selection" do
      assert {:ok, request} = parse(["output=info", "page=2"])
      assert request.page == 2
    end

    test "info accepts its complete request-control allowlist" do
      assert {:ok, %Spec{output: %Output{terminal: :info}}} =
               parse([
                 "output=info",
                 "filename=info.json",
                 "attachment",
                 "cb=v1",
                 "expires=1999999999",
                 "debug"
               ])
    end

    test "an explicit format rejects another codec's URL options" do
      assert ignores_option?(parse(["format=webp", "jpeg-options=progressive"]))
    end

    test "negotiated output accepts options for multiple codecs" do
      assert {:ok, %Spec{output: %Output{encoder_options: options}}} =
               parse(["jpeg-options=progressive", "webp-options=lossless"])

      assert Map.keys(options) |> Enum.sort() == [:jpeg, :webp]
    end

    test "PNG rejects enabled URL quality searches" do
      for option <- ["autoquality=75", "autoquality", "max-bytes=10000"] do
        assert ignores_option?(parse(["format=png", option]))
      end

      assert {:ok, %Spec{output: %Output{format: :png, autoquality: false}}} =
               parse(["format=png", "autoquality=false"])
    end

    test "lossless WebP ignores URL quality searches, as PNG does" do
      for option <- ["autoquality=75", "autoquality", "max-bytes=10000"] do
        assert ignores_option?(parse(["format=webp", "webp-options=lossless", option]))
      end

      refute ignores_option?(parse(["format=webp", "autoquality"]))
    end

    test "q conflicts with enabled URL autoquality" do
      assert {:error, {:invalid_request, diagnostics}} =
               parse(["q=80", "autoquality=78"])

      assert Enum.any?(diagnostics, &(&1.reason == :mutually_exclusive_options))
    end
  end

  describe "400s: Tier-2 inertness derivative-error suppression [API §Error diagnostics]" do
    test "a present-but-invalid w suppresses enlarge's own inertness complaint" do
      assert {:error, {:invalid_request, diagnostics}} = parse(["w=invalid", "enlarge"])
      reasons = Enum.map(diagnostics, & &1.reason)

      assert :invalid_dimension in reasons
      refute :inert_option in reasons
    end

    test "a present-but-invalid minimum dimension suppresses zoom inertness" do
      assert {:error, {:invalid_request, diagnostics}} = parse(["min-w=invalid", "zoom=2"])
      reasons = Enum.map(diagnostics, & &1.reason)

      assert :invalid_min_dimension in reasons
      refute :inert_option in reasons
    end

    test "a present-but-invalid w suppresses fit's own inertness complaint" do
      assert {:error, {:invalid_request, diagnostics}} = parse(["w=invalid", "fit=cover"])
      reasons = Enum.map(diagnostics, & &1.reason)

      assert :invalid_dimension in reasons
      refute :inert_option in reasons
    end

    test "a present-but-invalid crop suppresses anchor's own inertness complaint" do
      assert {:error, {:invalid_request, diagnostics}} =
               parse(["crop=abc,def", "anchor=top-left"])

      reasons = Enum.map(diagnostics, & &1.reason)

      assert :invalid_element in reasons
      refute :inert_option in reasons
    end

    test "a present-but-invalid crop suppresses crop ratio inertness" do
      assert {:error, {:invalid_request, diagnostics}} =
               parse(["crop=invalid", "crop-ratio=3:2"])

      reasons = Enum.map(diagnostics, & &1.reason)
      assert :invalid_arity in reasons
      refute :inert_option in reasons
    end

    test "a present-but-invalid crop ratio suppresses enlargement inertness" do
      assert {:error, {:invalid_request, diagnostics}} =
               parse(["crop=600,400", "crop-ratio=invalid", "crop-ratio-enlarge"])

      reasons = Enum.map(diagnostics, & &1.reason)
      assert :invalid_crop_ratio in reasons
      refute :inert_option in reasons
    end

    test "ignored options name the URL's own groups when an unset-only group drops out" do
      assert {:ok, %Spec{ignored: [%{reason: :inert_option, locations: [{:group, 1, :fit}]}]}} =
               parse(["w=unset", "-", "fit=cover"])
    end

    test "a present-but-invalid trim suppresses symmetry inertness" do
      assert {:error, {:invalid_request, diagnostics}} =
               parse(["trim=invalid", "trim-symmetry=v"])

      reasons = Enum.map(diagnostics, & &1.reason)
      assert :invalid_trim in reasons
      refute :inert_option in reasons

      assert Enum.any?(diagnostics, &(&1.message =~ "tolerance from 0 to 2147483647"))
    end

    test "invalid canvas dimensions suppress enabled-canvas inertness" do
      assert {:error, {:invalid_request, diagnostics}} =
               parse(["w=invalid", "h=200", "extend"])

      reasons = Enum.map(diagnostics, & &1.reason)
      assert :invalid_dimension in reasons
      refute :inert_option in reasons
    end

    test "an invalid canvas flag suppresses placement inertness" do
      assert {:error, {:invalid_request, diagnostics}} =
               parse(["w=300", "h=200", "extend=true", "extend-at=top-left"])

      reasons = Enum.map(diagnostics, & &1.reason)
      assert :true_spelled_bare in reasons
      refute :inert_option in reasons
    end

    test "an invalid anchor suppresses anchor offset inertness" do
      assert {:error, {:invalid_request, diagnostics}} =
               parse(["crop=600,400", "anchor=invalid", "anchor-offset=10,20"])

      reasons = Enum.map(diagnostics, & &1.reason)
      assert :invalid_anchor in reasons
      refute :inert_option in reasons
    end

    test "a present-but-invalid w suppresses focus's own inertness complaint (guide consumer via cover-fit)" do
      assert {:error, {:invalid_request, diagnostics}} =
               parse(["fit=cover", "w=invalid", "focus=0.5,0.5"])

      reasons = Enum.map(diagnostics, & &1.reason)

      assert :invalid_dimension in reasons
      refute :inert_option in reasons
    end

    test "a genuinely absent prerequisite still triggers the dependent's inertness (no w/h at all)" do
      assert ignores_option?(parse(["enlarge"]))
    end
  end

  describe "400s: empty pipeline groups" do
    test "info does not make an explicit empty pipeline group valid" do
      assert {:error, {:invalid_request, diagnostics}} = parse(["output=info", "-"])
      assert Enum.any?(diagnostics, &(&1.reason == :empty_pipeline_group))
    end

    test "leading separator" do
      assert {:error, {:invalid_request, diagnostics}} = parse(["-", "w=800"])
      assert Enum.any?(diagnostics, &(&1.reason == :empty_pipeline_group))
    end

    test "trailing separator" do
      assert {:error, {:invalid_request, diagnostics}} = parse(["w=800", "-"])
      assert Enum.any?(diagnostics, &(&1.reason == :empty_pipeline_group))
    end

    test "doubled separator" do
      assert {:error, {:invalid_request, diagnostics}} =
               parse(["w=800", "-", "-", "h=400"])

      assert Enum.any?(diagnostics, &(&1.reason == :empty_pipeline_group))
    end

    test "no separator at all is a single, legitimately-empty group and is not an error" do
      assert {:ok, %Spec{groups: [%Group{}]}} = parse([])
    end
  end

  describe "groups holding only request options" do
    test "a group of request options adds no group" do
      assert {:ok, %Spec{groups: [_]} = request} = parse(["w=800", "-", "format=webp"])
      assert {:ok, ^request} = parse(["w=800", "format=webp"])
    end

    test "a leading group of request options leaves request defaults on the first group" do
      config = [request_defaults: "w=100"]

      assert {:ok, %Spec{groups: [%Group{resize: %{w: 800}}]} = request} =
               parse(["format=webp", "-", "w=800"], "images/cat.jpg", config)

      assert {:ok, ^request} = parse(["w=800", "format=webp"], "images/cat.jpg", config)
    end

    test "a group holding only a preset reference adds no group" do
      config = [presets: %{"webp" => "format=webp"}]

      assert {:ok, %Spec{groups: [_]} = request} =
               parse(["w=800", "-", "preset=webp"], "images/cat.jpg", config)

      assert {:ok, ^request} = parse(["w=800", "preset=webp"], "images/cat.jpg", config)
    end

    test "only request options keep the single group" do
      assert {:ok, %Spec{groups: [%Group{}]} = request} = parse(["format=webp", "-", "q=70"])
      assert {:ok, ^request} = parse(["format=webp", "q=70"])
    end

    test "a preset fragment whose second group holds only request options is single-group" do
      config = [presets: %{"card" => "w=400/-/format=webp"}]

      assert {:ok,
              %Spec{groups: [%Group{resize: %{w: 400, h: 300}}], output: %Output{format: :webp}}} =
               parse(["preset=card", "h=300"], "images/cat.jpg", config)
    end

    test "diagnostics in later groups keep their spans" do
      {:ok, lexed} =
        ImagePipe.API.Path.extract("/format=webp/-/w=800/-/fit=cover/blur=x/src/cat.jpg", "")

      assert {:error, {:invalid_request, diagnostics}} = Parser.parse(lexed, mount([]))
      assert %Diagnostic{spans: [{23, 9}]} = Enum.find(diagnostics, &(&1.reason == :inert_option))
    end
  end

  describe "presets [API §Presets, trimmed to probe]" do
    # Empty request defaults change nothing, but the parse merges them, so it
    # takes the full expansion even when the URL names no preset.
    property "a parse with nothing to expand matches one that merges empty defaults" do
      segments =
        StreamData.member_of([
          "w=100",
          "h=50",
          "fit=cover",
          "anchor=smart",
          "anchor-offset=5,5",
          "crop=10,10",
          "region=0,0,50,50",
          "blur=1",
          "blur=2",
          "blur=bad",
          "nope=1",
          "format=webp",
          "q=80",
          "jpeg-options=progressive",
          "w=unset",
          "jpeg-options=unset,progressive",
          "-"
        ])

      check all options <- StreamData.list_of(segments, min_length: 1, max_length: 8),
                max_runs: 300 do
        path = Enum.join(["" | options] ++ ["src", "images/cat.jpg"], "/")

        case ImagePipe.API.Path.extract(path, "") do
          {:ok, lexed} ->
            assert Parser.parse(lexed, mount([])) ==
                     Parser.parse(lexed, mount(request_defaults: ""))

          {:error, _diagnostics} ->
            :ok
        end
      end
    end

    test "a named preset contributes options the URL never states" do
      config = [presets: %{"card" => "w=300/fit=cover"}]

      assert {:ok, request} = parse(["preset=card"], "images/cat.jpg", config)

      assert %Spec{
               groups: [
                 %Group{resize: %{w: 300, h: :auto, fit: :cover, enlarge: false}}
               ]
             } = request
    end

    test "request defaults apply with no preset= segment in the URL at all" do
      config = [request_defaults: "blur=2.5"]

      assert {:ok, %Spec{groups: [%Group{blur: 2.5}]}} =
               parse(["w=800"], "images/cat.jpg", config)
    end

    test "precedence chain: request defaults < named presets in URL order < explicit URL options" do
      config = [
        request_defaults: "blur=1",
        presets: %{"a" => "blur=2/trim=auto", "b" => "blur=3"}
      ]

      # explicit w=800 is untouched by any level; blur is set by the defaults,
      # displaced by "a", then displaced again by "b" (last-listed named
      # preset wins); trim survives from "a" since nothing displaces it.
      assert {:ok, request} = parse(["preset=a,b", "w=800"], "images/cat.jpg", config)

      assert %Spec{
               groups: [
                 %Group{
                   resize: %{w: 800, h: :auto, fit: :contain, enlarge: false},
                   blur: 3.0,
                   trim: :auto
                 }
               ]
             } = request
    end

    test "a modifier merges into the preset's set instead of replacing it" do
      config = [
        presets: %{
          "anchored" => "w=10/h=10/fit=cover/anchor=left/anchor-offset=1,1",
          "extended" => "extend/extend-at=top/w=10/h=10",
          "focused" => "w=10/h=10/fit=cover/focus=0.5,0.5"
        }
      ]

      for {preset, url, expected} <- [
            {"anchored", "anchor-offset=unset", "w=10/h=10/fit=cover/anchor=left"},
            {"anchored", "anchor-offset=5,5",
             "w=10/h=10/fit=cover/anchor=left/anchor-offset=5,5"},
            {"extended", "extend-at=unset", "extend/w=10/h=10"},
            {"extended", "extend-at=bottom", "extend/extend-at=bottom/w=10/h=10"},
            {"focused", "anchor-offset=5,5",
             "w=10/h=10/fit=cover/focus=0.5,0.5/anchor-offset=5,5"}
          ] do
        assert parse(["preset=#{preset}", url], "images/cat.jpg", config) ==
                 parse(String.split(expected, "/")),
               url
      end
    end

    test "an explicit URL option displaces every preset level for that key" do
      config = [request_defaults: "w=100", presets: %{"card" => "w=300"}]

      assert {:ok, request} = parse(["preset=card", "w=800"], "images/cat.jpg", config)
      assert %Spec{groups: [%Group{resize: %{w: 800}}]} = request
    end

    test "an unknown preset name is a 400" do
      assert {:error, {:invalid_request, diagnostics}} =
               parse(["preset=nope", "w=800"], "images/cat.jpg", presets: %{})

      assert Enum.any?(diagnostics, &(&1.reason == :unknown_preset))
    end

    test "a preset combined with an explicit dimension satisfies its own inertness prerequisite" do
      config = [presets: %{"cover" => "fit=cover"}]

      assert {:ok, %Spec{groups: [%Group{resize: %{fit: :cover}}]}} =
               parse(["preset=cover", "w=800"], "images/cat.jpg", config)
    end

    test "a preset named default applies only when selected" do
      config = [presets: %{"default" => "blur=2"}]

      assert {:ok, plain} = parse(["w=800"], "images/cat.jpg", config)
      assert plain == elem(parse(["w=800"]), 1)

      assert {:ok, %Spec{groups: [%Group{blur: 2.0}]}} =
               parse(["preset=default", "w=800"], "images/cat.jpg", config)
    end

    test "an empty preset contributes nothing" do
      config = [presets: %{"retired" => ""}]

      assert parse(["preset=retired", "w=800"], "images/cat.jpg", config) == parse(["w=800"])
    end

    test "a request names at most 16 presets, counting repeats in every group" do
      config = [presets: %{"soft" => "blur=2"}]
      names = fn count -> "preset=" <> Enum.map_join(1..count, ",", fn _i -> "soft" end) end

      assert {:ok, _spec} =
               parse([names.(8), "w=800", "-", names.(8)], "images/cat.jpg", config)

      assert {:error, {:invalid_request, [%Diagnostic{reason: :too_many_presets} = diagnostic]}} =
               parse([names.(8), "w=800", "-", names.(9)], "images/cat.jpg", config)

      assert diagnostic.message == "a request may name at most 16 presets"
    end

    test "too many presets fail before a preset lookup could run" do
      names = "preset=" <> Enum.map_join(1..17, ",", &"remote#{&1}")

      assert {:error, {:invalid_request, [%Diagnostic{reason: :too_many_presets}]}} =
               Parser.preset_names(lexed([names], "images/cat.jpg"))
    end

    property "a preset's position within its group does not change the request" do
      config = [presets: %{"mark" => "blur=2/format=webp"}]
      segments = ["preset=mark", "trim=auto", "w=800", "sharpen=1"]

      check all keys <- StreamData.list_of(StreamData.integer(), length: length(segments)) do
        shuffled =
          segments |> Enum.zip(keys) |> Enum.sort_by(&elem(&1, 1)) |> Enum.map(&elem(&1, 0))

        assert parse(["w=100", "-" | shuffled], "images/cat.jpg", config) ==
                 parse(["w=100", "-" | segments], "images/cat.jpg", config)
      end
    end

    property "an overridden-away preset never changes the canonical %Spec{}" do
      check all preset_w <- StreamData.integer(1..4000),
                url_w <- StreamData.integer(1..4000) do
        config = [presets: %{"card" => "w=#{preset_w}"}]

        assert parse(["preset=card", "w=#{url_w}"], "images/cat.jpg", config) ==
                 parse(["w=#{url_w}"])
      end
    end
  end

  describe "unset [API §Presets]" do
    test "key=unset canonicalizes like an absent option, for every option" do
      for %OptionSpec{key: key} <- OptionSpec.all(), key != "preset" do
        base = if key == "blur", do: "sharpen=1", else: "blur=2"

        assert parse([base, key <> "=unset"]) == parse([base]),
               "expected #{key}=unset to equal an absent #{key}"
      end
    end

    test "key=unset next to an unknown preset reports the unknown preset, for every option" do
      for %OptionSpec{key: key} <- OptionSpec.all(), key != "preset" do
        assert {:error, {:invalid_request, diagnostics}} =
                 parse(["preset=nope", key <> "=unset"], "images/cat.jpg", presets: %{}),
               "expected #{key}=unset with an unknown preset to be rejected"

        assert Enum.any?(diagnostics, &(&1.reason == :unknown_preset))
      end
    end

    test "unset removes a preset's option and the options that depend on it" do
      config = [presets: %{"brand" => "w=300/wm=logo/wm-opacity=0.5/wm-at=top"}]

      assert parse(["preset=brand", "wm=unset"], "images/cat.jpg", config) ==
               parse(["w=300"])
    end

    test "unset restores the host configuration for request options" do
      config = [request_defaults: "format=webp/q=60/format-q=avif:50/jpeg-options=progressive"]

      assert parse(
               ["w=800", "format=unset", "q=unset", "format-q=unset", "jpeg-options=unset"],
               "images/cat.jpg",
               config
             ) == parse(["w=800"])
    end

    test "a preset's unset clears request defaults" do
      config = [
        request_defaults: "blur=2/format=webp",
        presets: %{"plain" => "blur=unset/format=unset"}
      ]

      assert parse(["preset=plain", "w=800"], "images/cat.jpg", config) == parse(["w=800"])
    end

    test "unset clears the option's override family" do
      config = [presets: %{"tile" => "region=0,0,10,10"}]

      assert parse(["preset=tile", "crop=unset", "w=800"], "images/cat.jpg", config) ==
               parse(["w=800"])
    end

    test "unset clears inherited options whose requirement is gone" do
      config = [
        presets: %{
          "card" => "w=800/fit=cover/anchor=smart/enlarge/zoom=2",
          "trimmed" => "trim=auto/trim-symmetry=h",
          "framed" => "extend/extend-at=top/w=10/h=10",
          "ratio" => "crop=100,100/crop-ratio=3:2/crop-ratio-enlarge"
        }
      ]

      assert parse(["preset=card", "w=unset", "blur=2"], "images/cat.jpg", config) ==
               parse(["blur=2"])

      assert parse(["preset=trimmed", "trim=unset", "blur=2"], "images/cat.jpg", config) ==
               parse(["blur=2"])

      assert parse(["preset=framed", "extend=unset"], "images/cat.jpg", config) ==
               parse(["w=10", "h=10"])

      assert parse(["preset=ratio", "crop=unset", "blur=2"], "images/cat.jpg", config) ==
               parse(["blur=2"])
    end

    test "a group holding only unsets keeps the request defaults out of later groups" do
      config = [request_defaults: "w=200"]

      assert parse(["w=unset", "-", "blur=2"], "images/cat.jpg", config) == parse(["blur=2"])

      assert parse(["w=unset", "format=webp", "-", "blur=2"], "images/cat.jpg", config) ==
               parse(["blur=2", "format=webp"])

      # A first group of only request options is no group of its own.
      config = [request_defaults: "w=200", presets: %{"webp" => "format=webp"}]

      assert parse(["preset=webp", "-", "crop=100,100"], "images/cat.jpg", config) ==
               parse(["format=webp", "-", "crop=100,100"], "images/cat.jpg", config)
    end

    test "a pipeline preset's group holding only unsets clears the request defaults" do
      config = [request_defaults: "blur=3", presets: %{"p" => "blur=unset/-/w=100"}]

      assert parse(["preset=p"], "images/cat.jpg", config) == parse(["w=100"])

      config = [
        request_defaults: "wm-src64=bG9nby5wbmc",
        presets: %{"nowm" => "wm-src64=unset/-/blur=1"}
      ]

      assert parse(["preset=nowm"], "images/cat.jpg", config) == parse(["blur=1"])
    end

    property "a pipeline preset parses as its groups written in the URL" do
      options = ["blur=3", "w=200", "format=webp", "wm-src64=bG9nby5wbmc", "sharpen=1"]
      key = &(&1 |> String.split("=") |> hd())

      check all defaults <- StreamData.member_of(options),
                unsets <- StreamData.list_of(StreamData.member_of(options), min_length: 1),
                group <- StreamData.member_of(["w=100", "h=50", "blur=1"]) do
        groups = [Enum.map_join(Enum.uniq_by(unsets, key), "/", &"#{key.(&1)}=unset"), group]
        config = [request_defaults: defaults, presets: %{"p" => Enum.join(groups, "/-/")}]
        inline = groups |> Enum.intersperse("-") |> Enum.flat_map(&String.split(&1, "/"))

        assert parse(["preset=p"], "images/cat.jpg", config) ==
                 parse(inline, "images/cat.jpg", config)
      end
    end

    test "a preset with a group holding only unsets is a pipeline preset" do
      config = [
        presets: %{"p" => "blur=unset/-/w=100", "last" => "w=100/-/blur=unset", "r" => "preset=p"}
      ]

      for preset <- ["p", "last", "r"] do
        assert {:error,
                {:invalid_request, [%Diagnostic{reason: :pipeline_preset_with_group_options}]}} =
                 parse(["preset=#{preset}", "blur=1"], "images/cat.jpg", config)
      end
    end

    test "a group holding only request options doesn't make a pipeline preset" do
      config = [
        presets: %{
          "p" => "w=100/-/format=webp",
          "webp" => "format=webp",
          "nested" => "w=100/-/preset=webp"
        }
      ]

      for preset <- ["p", "nested"] do
        assert parse(["preset=#{preset}", "blur=1"], "images/cat.jpg", config) ==
                 parse(["w=100", "blur=1", "format=webp"])
      end
    end

    test "unset keeps inherited options whose requirement still holds" do
      config = [
        presets: %{
          "box" => "w=800/h=600/fit=cover/anchor=smart",
          "crop" => "w=800/fit=cover/crop=100,100/anchor=smart"
        }
      ]

      assert parse(["preset=box", "w=unset"], "images/cat.jpg", config) ==
               parse(["h=600", "fit=cover", "anchor=smart"])

      assert parse(["preset=crop", "w=unset"], "images/cat.jpg", config) ==
               parse(["crop=100,100", "anchor=smart"])
    end

    test "unset does not clear explicit options that depend on it" do
      config = [presets: %{"card" => "w=800"}]

      assert ignores_option?(
               parse(["preset=card", "w=unset", "fit=cover"], "images/cat.jpg", config)
             )
    end

    test "a request watermark source replaces a preset's watermark" do
      config = [presets: %{"brand" => "w=300/wm=logo/wm-opacity=0.5"}]

      assert parse(["preset=brand", "wm-src64=bG9nby5wbmc"], "images/cat.jpg", config) ==
               parse(["w=300", "wm-src64=bG9nby5wbmc", "wm-opacity=0.5"])
    end

    test "unset is not a detect class" do
      assert {:error, {:invalid_request, [%Diagnostic{reason: :invalid_detect}]}} =
               parse(["w=800", "fit=cover", "detect=car,unset"])
    end
  end

  describe "layer resolution [API §Presets]" do
    test "an unset q restores the per-format qualities a preset's q replaced" do
      config = [request_defaults: "format-q=avif:50", presets: %{"q80" => "q=80"}]

      assert parse(["preset=q80", "q=unset", "w=800"], "images/cat.jpg", config) ==
               parse(["w=800"], "images/cat.jpg", config)
    end

    test "a replaced region restores the guide it cleared" do
      config = [
        request_defaults: "crop=300,300/anchor=top",
        presets: %{"r" => "region=0,0,50,50"}
      ]

      assert parse(["preset=r", "crop=50,50"], "images/cat.jpg", config) ==
               parse(["crop=50,50", "anchor=top"])
    end

    test "an unset a higher layer replaces counts as never written" do
      for {defaults, presets, with_unset, without} <- [
            {"crop=30pct,30pct/crop-ratio=3:2",
             %{"no" => "crop=unset", "c" => "crop=50pct,50pct"},
             ["preset=no", "crop=50pct,50pct"], ["crop=50pct,50pct"]},
            {"crop=30pct,30pct/crop-ratio=3:2",
             %{"no" => "crop=unset", "c" => "crop=50pct,50pct"}, ["preset=no,c"], ["preset=c"]},
            {"w=300/enlarge", %{"no" => "w=unset"}, ["preset=no", "w=200"], ["w=200"]},
            {"w=300/h=200/fit=cover/anchor=top", %{"no" => "fit=unset"},
             ["preset=no", "fit=cover"], ["fit=cover"]}
          ] do
        config = [request_defaults: defaults, presets: presets]

        assert parse(with_unset, "images/cat.jpg", config) ==
                 parse(without, "images/cat.jpg", config),
               inspect(with_unset)
      end
    end

    property "an unset the URL replaces resolves as if the preset didn't write it" do
      defaults = ~w(crop=30pct,30pct crop-ratio=3:2 w=300 enlarge h=200 fit=cover anchor=top q=70)
      replacements = ~w(crop=50pct,50pct w=200 fit=contain anchor=bottom q=60)

      check all picks <- StreamData.list_of(StreamData.boolean(), length: length(defaults)),
                defaults = for({default, true} <- Enum.zip(defaults, picks), do: default),
                replacement <- StreamData.member_of(replacements),
                extra <- StreamData.member_of(["", "blur=1"]) do
        [key, _value] = String.split(replacement, "=", parts: 2)

        config = [
          request_defaults: Enum.join(defaults, "/"),
          presets: %{
            "a" => Enum.join(Enum.reject([key <> "=unset", extra], &(&1 == "")), "/"),
            "b" => extra
          }
        ]

        assert parse(["preset=a", replacement], "images/cat.jpg", config) ==
                 parse(["preset=b", replacement], "images/cat.jpg", config)
      end
    end

    test "a nested preset resolves like listing its parts" do
      config = [
        request_defaults: "format-q=avif:50",
        presets: %{"a" => "q=80", "b" => "q=unset", "card" => "preset=a,b"}
      ]

      assert parse(["preset=card", "w=800"], "images/cat.jpg", config) ==
               parse(["preset=a,b", "w=800"], "images/cat.jpg", config)

      assert parse(["preset=card", "w=800"], "images/cat.jpg", config) ==
               parse(["w=800"], "images/cat.jpg", config)
    end

    property "nesting any prefix of a preset list resolves like listing it" do
      writes = ~w(q=80 q=unset format-q=avif:50 crop=100,100 region=0,0,50,50 region=unset
                  anchor=top w=200 w=unset fit=cover)

      check all defaults <-
                  StreamData.list_of(
                    StreamData.member_of(~w(format-q=webp:70 crop=200,200 anchor=bottom)),
                    max_length: 3
                  ),
                layers <-
                  StreamData.list_of(StreamData.member_of(writes), min_length: 2, max_length: 4),
                split <- StreamData.integer(1..length(layers)),
                max_runs: 1000 do
        names = Enum.map(Enum.with_index(layers), fn {_write, i} -> "l#{i}" end)
        {nested, rest} = Enum.split(names, split)

        presets =
          names
          |> Enum.zip(layers)
          |> Map.new()
          |> Map.put("n", "preset=" <> Enum.join(nested, ","))

        defaults = defaults |> Enum.uniq_by(&(&1 |> String.split("=") |> hd())) |> Enum.join("/")
        defaults = if defaults == "", do: nil, else: defaults
        config = [request_defaults: defaults, presets: presets]

        if match?({:ok, _}, Presets.compile(presets, defaults)) do
          listed = parse(["preset=" <> Enum.join(names, ","), "blur=1"], "images/cat.jpg", config)

          via_nested =
            parse(["preset=" <> Enum.join(["n" | rest], ","), "blur=1"], "images/cat.jpg", config)

          assert result_shape(listed) == result_shape(via_nested)
        end
      end
    end
  end

  describe "layered output options" do
    test "encoder options merge field by field across layers" do
      config = [request_defaults: "jpeg-options=progressive,quant-table:3"]

      assert {:ok, %Spec{output: %Output{encoder_options: %{jpeg: jpeg}}}} =
               parse(
                 ["w=800", "jpeg-options=progressive:false,trellis-quant"],
                 "images/cat.jpg",
                 config
               )

      assert jpeg == %JpegOptions{interlace: false, quant_table: 3, trellis_quant: true}
    end

    test "format-q merges format by format across layers" do
      config = [request_defaults: "format-q=webp:70,avif:60"]

      assert {:ok, %Spec{output: %Output{format_qualities: qualities}}} =
               parse(["w=800", "format-q=avif:50"], "images/cat.jpg", config)

      assert qualities == %{webp: {:quality, 70}, avif: {:quality, 50}}
    end

    test "a leading unset clears lower layers before applying the rest" do
      config = [request_defaults: "jpeg-options=progressive,quant-table:3/format-q=webp:70"]

      assert {:ok, %Spec{output: output}} =
               parse(
                 ["w=800", "jpeg-options=unset,trellis-quant", "format-q=unset,avif:50"],
                 "images/cat.jpg",
                 config
               )

      assert output.encoder_options == %{jpeg: %JpegOptions{trellis_quant: true}}
      assert output.format_qualities == %{avif: {:quality, 50}}
    end

    test "a preset's leading unset clears request defaults" do
      config = [
        request_defaults: "jpeg-options=quant-table:3",
        presets: %{"fresh" => "jpeg-options=unset,progressive"}
      ]

      assert {:ok, %Spec{output: %Output{encoder_options: %{jpeg: jpeg}}}} =
               parse(
                 ["preset=fresh", "w=800", "jpeg-options=trellis-quant"],
                 "images/cat.jpg",
                 config
               )

      assert jpeg == %JpegOptions{interlace: true, trellis_quant: true}
    end

    test "a nested preset keeps its reference's leading unset" do
      config = [
        request_defaults: "jpeg-options=quant-table:3",
        presets: %{
          "fresh" => "jpeg-options=unset",
          "print" => "preset=fresh/jpeg-options=progressive"
        }
      ]

      assert {:ok, %Spec{output: %Output{encoder_options: %{jpeg: jpeg}}}} =
               parse(["preset=print", "w=800"], "images/cat.jpg", config)

      assert jpeg == %JpegOptions{interlace: true}
    end

    test "a later layer's q clears lower layers' format-q" do
      config = [request_defaults: "format-q=webp:70", presets: %{"hi" => "q=90"}]

      assert {:ok, %Spec{output: output}} =
               parse(["preset=hi", "w=800", "format-q=avif:50"], "images/cat.jpg", config)

      assert output.quality == 90
      assert output.format_qualities == %{avif: {:quality, 50}}
    end

    test "a later layer's format-q keeps lower layers' q" do
      config = [request_defaults: "q=90"]

      assert {:ok, %Spec{output: output}} =
               parse(["w=800", "format-q=avif:50"], "images/cat.jpg", config)

      assert output.quality == 90
      assert output.format_qualities == %{avif: {:quality, 50}}
    end

    test "unset must lead once and be followed by values" do
      for value <- [
            "jpeg-options=progressive,unset",
            "jpeg-options=unset,",
            "format-q=unset,",
            "jpeg-options=unset,unset,progressive",
            "format-q=unset,unset,avif:50"
          ] do
        assert {:error, {:invalid_request, [_diagnostic]}} = parse(["w=800", value]), value
      end
    end
  end
end
