defmodule ImagePipe.Plan.Spec do
  # Canonical request data shared by parsing and execution.
  #
  # Groups express fixed-order transform intent. Output holds sparse request
  # policy before format negotiation. `build/2` normalizes typed, validated
  # intent supplied by request frontends. Delivery controls and request gates travel
  # with this data without contributing to pixel identity. `ignored` lists the
  # inert options the request itself wrote, which `settle/5` dropped; it is a
  # report, not request data.
  @moduledoc false

  alias ImagePipe.Plan.Angle
  alias ImagePipe.Plan.Spec.Group
  alias ImagePipe.Plan.Spec.Issue
  alias ImagePipe.Plan.Spec.Output
  alias ImagePipe.Plan.Spec.Validation

  @zero_offset {{:px, 0}, {:px, 0}}

  @enforce_keys [:groups, :output]
  defstruct groups: [],
            output: nil,
            orient: :auto,
            page: nil,
            filename: nil,
            attachment?: false,
            cachebuster: nil,
            priority: :normal,
            transient?: false,
            expires: nil,
            debug?: false,
            ignored: []

  @type t :: %__MODULE__{
          groups: [Group.t()],
          output: Output.t(),
          orient: :auto | :none,
          page: non_neg_integer() | nil,
          filename: String.t() | nil,
          attachment?: boolean(),
          cachebuster: String.t() | nil,
          priority: :normal | :low,
          transient?: boolean(),
          expires: pos_integer() | nil,
          debug?: boolean(),
          ignored: [Issue.t()]
        }

  # Validates merged request options and drops the inert ones. Dropping one
  # can leave another without its prerequisite, so it repeats until none is
  # left, and a group left empty is dropped. Options whose prerequisite is
  # malformed (`invalid`) stay unreported in every pass. `explicit?` tells
  # whether the request itself wrote the option at a location: only those
  # locations are returned, as warnings, or alongside the errors. Inherited
  # ones drop silently, since presets and request defaults are written for
  # many requests.
  defp settle(groups, options, invalid, watermarks, explicit?) do
    {inert, errors} =
      groups
      |> Validation.errors(options, invalid, watermarks)
      |> Enum.split_with(&(&1.severity == :warning))

    case errors do
      [] ->
        {groups, options, dropped} = drop_inert(groups, options, invalid, inert, [])
        {groups, options, full_frame} = drop_full_frame(groups, options, invalid)
        {:ok, groups, options, explicit(dropped ++ full_frame, explicit?)}

      errors ->
        {:error, errors ++ explicit(inert, explicit?)}
    end
  end

  defp explicit(issues, explicit?) do
    for issue <- issues,
        locations = Enum.filter(issue.locations, explicit?),
        locations != [],
        do: %{issue | locations: locations}
  end

  # A crop or region covering the whole frame changes no pixels, so it is
  # dropped to share identity with no crop at all, together with the options
  # it alone made useful. A crop ratio still reshapes a full-frame crop.
  defp drop_full_frame(groups, options, invalid) do
    case full_frame_issues(groups) do
      [] ->
        {groups, options, []}

      full_frame ->
        groups = Enum.map(groups, &drop_full_frame_group/1)

        inert =
          groups
          |> Validation.errors(options, invalid, nil)
          |> Enum.filter(&(&1.severity == :warning))

        {groups, options, dropped} = drop_inert(groups, options, invalid, inert, [])
        {groups, options, full_frame ++ dropped}
    end
  end

  defp full_frame_issues(groups) do
    for {group, index} <- Enum.with_index(groups),
        {key, value} <- Enum.sort(group),
        full_frame?(key, value, group),
        do: %Issue{
          reason: :inert_option,
          locations: [{:group, index, key}],
          detail: :full_frame,
          severity: :warning
        }
  end

  defp drop_full_frame_group(group),
    do: Map.reject(group, fn {key, value} -> full_frame?(key, value, group) end)

  defp full_frame?(:region, {{_, x}, {_, y}, {:pct, width}, {:pct, height}}, _group),
    do: x == 0 and y == 0 and width == 100 and height == 100

  defp full_frame?(:crop, {{:pct, width}, {:pct, height}}, group),
    do: width == 100 and height == 100 and not Map.has_key?(group, :crop_ratio)

  defp full_frame?(_key, _value, _group), do: false

  defp drop_inert(groups, options, _invalid, [], dropped) do
    case Enum.reject(groups, &(&1 == %{})) do
      [] -> {[%{}], options, dropped}
      groups -> {groups, options, dropped}
    end
  end

  defp drop_inert(groups, options, invalid, inert, dropped) do
    locations = Enum.flat_map(inert, & &1.locations)

    groups =
      groups
      |> Enum.with_index()
      |> Enum.map(fn {group, index} ->
        Map.drop(group, for({:group, ^index, key} <- locations, do: key))
      end)

    options = Map.drop(options, for({:request, key} <- locations, do: key))

    next =
      groups
      |> Validation.errors(options, invalid, nil)
      |> Enum.filter(&(&1.severity == :warning))

    drop_inert(groups, options, invalid, next, dropped ++ inert)
  end

  # Settles expanded groups, numbered by position, and builds the request
  # with the inert options the request wrote as its warnings.
  @doc false
  @spec resolve(
          %{non_neg_integer() => map()},
          map(),
          MapSet.t(Issue.location()),
          Validation.watermarks(),
          (Issue.location() -> boolean())
        ) :: {:ok, t()} | {:error, [Issue.t()]}
  def resolve(groups, options, invalid, watermarks, explicit?) do
    groups = groups |> Enum.sort() |> Enum.map(&elem(&1, 1))

    with {:ok, groups, options, warnings} <-
           settle(groups, options, invalid, watermarks, explicit?),
         do: {:ok, %{build(groups, options) | ignored: warnings}}
  end

  @doc false
  @spec build([map()], map()) :: t()
  def build(groups, options) do
    groups = Enum.map(groups, &assemble_group/1)

    %__MODULE__{
      groups: groups,
      output: assemble_output(options),
      orient: Map.get(options, :orient, :auto),
      page: Map.get(options, :page),
      filename: Map.get(options, :filename),
      attachment?: Map.get(options, :attachment, false),
      cachebuster: Map.get(options, :cachebuster),
      priority: Map.get(options, :priority, :normal),
      transient?: Map.get(options, :transient, false),
      expires: Map.get(options, :expires),
      debug?: Map.get(options, :debug, false)
    }
  end

  defp assemble_group(group_map) do
    resize = assemble_resize(group_map)

    %Group{
      rotate: assemble_rotation(Map.get(group_map, :rotate, 0)),
      flip: Map.get(group_map, :flip),
      gray: Map.get(group_map, :gray, false),
      bitonal: Map.get(group_map, :bitonal, false),
      dpr: Map.get(group_map, :dpr, 1.0),
      trim: assemble_trim(Map.get(group_map, :trim)),
      trim_symmetry: Map.get(group_map, :trim_symmetry),
      region: assemble_region(Map.get(group_map, :region)),
      crop: assemble_lengths(Map.get(group_map, :crop)),
      crop_ratio: Map.get(group_map, :crop_ratio),
      crop_ratio_enlarge: Map.get(group_map, :crop_ratio_enlarge, false),
      guide: assemble_guide(group_map, resize != nil),
      anchor_offset: assemble_anchor_offset(Map.get(group_map, :anchor_offset)),
      resize: resize,
      canvas: assemble_canvas(group_map),
      blur: assemble_blur(Map.get(group_map, :blur)),
      progressive_blur: assemble_progressive_blur(Map.get(group_map, :progressive_blur)),
      sharpen: assemble_zero_identity(Map.get(group_map, :sharpen)),
      pixelate: assemble_one_identity(Map.get(group_map, :pixelate)),
      monochrome: assemble_intensity_effect(Map.get(group_map, :monochrome)),
      duotone: assemble_intensity_effect(Map.get(group_map, :duotone)),
      brightness: assemble_zero_identity(Map.get(group_map, :brightness)),
      contrast: assemble_one_identity(Map.get(group_map, :contrast)),
      saturation: assemble_one_identity(Map.get(group_map, :saturation)),
      colorize: assemble_opacity_effect(Map.get(group_map, :colorize)),
      gradient: assemble_opacity_effect(Map.get(group_map, :gradient)),
      pad: assemble_padding(Map.get(group_map, :padding)),
      bg: assemble_bg(Map.get(group_map, :background)),
      watermark: assemble_watermark(group_map)
    }
  end

  defp assemble_rotation(angle) do
    case Angle.rotation(angle) do
      0 -> nil
      angle -> angle
    end
  end

  defp assemble_anchor_offset(nil), do: nil

  defp assemble_anchor_offset(offset) do
    case normalize_offset(offset) do
      {{:px, 0}, {:px, 0}} -> nil
      normalized -> normalized
    end
  end

  defp assemble_canvas(group_map) do
    mode =
      cond do
        Map.get(group_map, :extend, false) -> :box
        Map.get(group_map, :extend_ratio, false) -> :ratio
        true -> nil
      end

    if mode do
      %{
        mode: mode,
        at: Map.get(group_map, :extend_at, :center),
        offset:
          group_map
          |> Map.get(:extend_offset, {{:px, 0}, {:px, 0}})
          |> normalize_offset()
      }
    end
  end

  # A zero effective opacity draws nothing, so it shares identity with absence.
  defp assemble_watermark(group_map) do
    asset = watermark_asset(group_map)
    opacity = Map.get(group_map, :watermark_opacity, 1.0)

    if asset != nil and opacity != 0 do
      tile = Map.get(group_map, :watermark_tile, false)

      %{
        asset: asset,
        opacity: opacity * 1.0,
        scale: Map.get(group_map, :watermark_scale),
        at: Map.get(group_map, :watermark_at, :center),
        offset: group_map |> Map.get(:watermark_offset, @zero_offset) |> normalize_offset(),
        tile: tile,
        gap:
          if(tile,
            do: group_map |> Map.get(:watermark_gap, @zero_offset) |> normalize_offset(),
            else: @zero_offset
          )
      }
    end
  end

  defp watermark_asset(group_map) do
    cond do
      Map.has_key?(group_map, :watermark) ->
        {:name, Map.fetch!(group_map, :watermark)}

      Map.has_key?(group_map, :watermark_source) ->
        {:src, Map.fetch!(group_map, :watermark_source)}

      Map.has_key?(group_map, :watermark_token) ->
        {:enc, Map.fetch!(group_map, :watermark_token)}

      true ->
        nil
    end
  end

  defp normalize_offset({x, y}), do: {normalize_zero_length(x), normalize_zero_length(y)}
  defp normalize_zero_length({_unit, value}) when value == 0, do: {:px, 0}
  defp normalize_zero_length({unit, value}), do: {unit, value * 1.0}

  defp assemble_resize(group_map) do
    if resize_intent?(group_map) do
      %{
        w: Map.get(group_map, :width, :auto),
        h: Map.get(group_map, :height, :auto),
        min_w: Map.get(group_map, :min_width),
        min_h: Map.get(group_map, :min_height),
        fit: Map.get(group_map, :fit, :contain),
        enlarge: Map.get(group_map, :enlarge, false),
        zoom: Map.get(group_map, :zoom, {1.0, 1.0}),
        kernel: Map.get(group_map, :kernel, :lanczos3)
      }
    end
  end

  # One anchor/focus guides both explicit crop and cover-family resize crop.
  # A consumer without a guide receives the canonical default, anchor=center.
  defp assemble_guide(group_map, resize_intent?) do
    cond do
      Map.has_key?(group_map, :anchor) ->
        case Map.fetch!(group_map, :anchor) do
          :smart -> {:anchor_smart}
          :smart_face -> {:smart, :face_assist}
          anchor -> {:anchor, anchor}
        end

      Map.has_key?(group_map, :focus) ->
        {fx, fy} = Map.fetch!(group_map, :focus)
        {:focus, fraction(fx), fraction(fy)}

      Map.has_key?(group_map, :detect) ->
        {:detect, assemble_detection(Map.fetch!(group_map, :detect))}

      guide_consumer?(group_map, resize_intent?) ->
        {:anchor, :center}

      true ->
        nil
    end
  end

  defp assemble_detection(pairs) do
    classes = Enum.map(pairs, &elem(&1, 0))
    selection = if :all in classes, do: :all, else: Enum.sort(classes)

    raw =
      Map.new(pairs, fn
        {:all, weight} -> {:default, weight}
        pair -> pair
      end)

    default = Map.get(raw, :default, 1.0)

    weights =
      Map.reject(raw, fn
        {:default, weight} -> weight == 1.0
        {_class, weight} -> weight == default
      end)

    {selection, uniform_weight(selection, weights)}
  end

  # Detecting every class with one weight scales every region the same, so it
  # doesn't move the crop. A class list keeps it: a detector can return
  # regions outside the list, which get the default weight of 1.
  defp uniform_weight(:all, %{default: _weight} = weights) when map_size(weights) == 1,
    do: %{}

  defp uniform_weight(_selection, weights), do: weights

  defp assemble_trim(nil), do: nil
  defp assemble_trim(:auto), do: :auto
  # Default tolerance matches the automatic trim threshold.
  defp assemble_trim({color, nil}), do: {color, 10}
  defp assemble_trim({color, tolerance}), do: {color, integral(tolerance)}

  defp assemble_blur(nil), do: nil
  defp assemble_blur(sigma) when sigma == 0.0, do: nil
  defp assemble_blur(sigma), do: sigma

  defp assemble_progressive_blur(nil), do: nil
  defp assemble_progressive_blur(%{sigma: sigma}) when sigma == 0.0, do: nil
  defp assemble_progressive_blur(effect), do: assemble_band(effect)

  defp assemble_zero_identity(nil), do: nil
  defp assemble_zero_identity(value) when value == 0, do: nil
  defp assemble_zero_identity(value), do: value

  defp assemble_one_identity(nil), do: nil
  defp assemble_one_identity(value) when value == 1, do: nil
  defp assemble_one_identity(value), do: value

  defp assemble_intensity_effect(nil), do: nil
  defp assemble_intensity_effect(%{intensity: intensity}) when intensity == 0, do: nil
  defp assemble_intensity_effect(effect), do: effect

  defp assemble_opacity_effect(nil), do: nil
  defp assemble_opacity_effect(%{opacity: opacity}) when opacity == 0, do: nil

  defp assemble_opacity_effect(%{angle: _angle} = effect), do: assemble_band(effect)

  defp assemble_opacity_effect(effect), do: effect

  defp assemble_band(%{angle: angle, start: start, stop: stop} = effect),
    do: %{effect | angle: Angle.normalize(angle), start: fraction(start), stop: fraction(stop)}

  defp assemble_padding({0, 0, 0, 0}), do: nil
  defp assemble_padding(padding), do: padding

  defp assemble_bg(nil), do: nil
  defp assemble_bg({{r, g, b}, nil}), do: {r, g, b, 1.0}
  defp assemble_bg({{r, g, b}, alpha}), do: {r, g, b, fraction(alpha)}

  # A zero origin is the same in any unit, so it takes one spelling and one
  # cache key, as an offset does.
  defp assemble_region(nil), do: nil

  defp assemble_region(region) do
    {x, y, width, height} = assemble_lengths(region)
    {normalize_zero_origin(x), normalize_zero_origin(y), width, height}
  end

  defp normalize_zero_origin({_unit, 0}), do: {:px, 0}
  defp normalize_zero_origin(length), do: length

  defp assemble_lengths(nil), do: nil

  defp assemble_lengths(lengths) do
    lengths
    |> Tuple.to_list()
    |> Enum.map(fn {unit, value} -> {unit, integral(value)} end)
    |> List.to_tuple()
  end

  # Equal numbers share one term, so equivalent spellings share identity.
  # Whole pixel counts and tolerances are integers. Fractions are floats, and
  # a negative zero is zero.
  defp integral(value) when value == trunc(value), do: trunc(value)
  defp integral(value), do: value

  defp fraction(value) when value == 0, do: 0.0
  defp fraction(value), do: value * 1.0

  # Other terminals keep the image options so runtime output checks validate
  # them as for an image request. Their identity leaves them out.
  defp assemble_output(options) do
    case Map.get(options, :terminal, :image) do
      {:info, placeholders} ->
        %{assemble_image_output(options, :info) | placeholders: Enum.sort(placeholders)}

      terminal ->
        assemble_image_output(options, terminal)
    end
  end

  defp assemble_image_output(options, terminal) do
    %Output{
      terminal: terminal,
      format: Map.get(options, :format),
      quality: Map.get(options, :quality),
      metadata: Map.get(options, :metadata),
      color_profile: Map.get(options, :color_profile),
      hdr: Map.get(options, :hdr),
      format_qualities: Map.get(options, :format_qualities, %{}),
      autoquality: Map.get(options, :autoquality),
      max_bytes: Map.get(options, :max_bytes),
      dpi: Map.get(options, :dpi),
      encoder_options: assemble_encoder_options(options)
    }
  end

  defp assemble_encoder_options(request_map) do
    for {key, format} <- [
          {:jpeg_options, :jpeg},
          {:png_options, :png},
          {:webp_options, :webp},
          {:avif_options, :avif}
        ],
        Map.has_key?(request_map, key),
        options = Map.fetch!(request_map, key),
        Enum.any?(Map.from_struct(options), fn {_field, value} -> not is_nil(value) end),
        into: %{},
        do: {format, options}
  end

  defp resize_intent?(options) do
    Enum.any?([:width, :height, :min_width, :min_height], fn key ->
      is_integer(Map.get(options, key))
    end)
  end

  defp guide_consumer?(options, resize_intent?) do
    Map.has_key?(options, :crop) or (resize_intent? and Validation.cover_fit?(options))
  end
end
