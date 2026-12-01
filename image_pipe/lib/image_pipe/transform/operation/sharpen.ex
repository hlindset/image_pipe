defmodule ImagePipe.Transform.Operation.Sharpen do
  # Executable sharpen operation.
  @moduledoc false

  import ImagePipe.Transform.State

  alias ImagePipe.Transform.Operation.AlphaPremultiply
  alias ImagePipe.Transform.Rounding
  alias ImagePipe.Transform.State
  alias Vix.Vips.Image, as: VipsImage
  alias Vix.Vips.Operation

  @enforce_keys [:sigma]
  defstruct [:sigma]

  @type t :: %__MODULE__{sigma: float()}

  def execute(%__MODULE__{sigma: sigma}, %State{} = state) do
    case AlphaPremultiply.with_alpha_premultiplied(state.image, &sharpen(&1, sigma)) do
      {:ok, image} -> {:ok, set_image(state, image)}
      {:error, error} -> {:error, {__MODULE__, error}}
    end
  end

  # libvips converts to LabS and back, and each conversion of an image with
  # alpha splits the alpha band off and joins it again. That roughly doubles
  # the depth of the lazy graph, which libvips recurses through when it frees
  # it. Sharpening the colour bands alone and joining alpha once avoids it.
  defp sharpen(image, sigma) do
    if Image.has_alpha?(image),
      do: sharpen_beside_alpha(image, sigma),
      else: sharpen_colour(image, sigma)
  end

  defp sharpen_beside_alpha(image, sigma) do
    colour_bands = VipsImage.bands(image) - 1

    with {:ok, colour} <- Operation.extract_band(image, 0, n: colour_bands),
         {:ok, alpha} <- Operation.extract_band(image, colour_bands),
         {:ok, sharpened} <- sharpen_colour(colour, sigma),
         {:ok, joined} <- Operation.bandjoin([sharpened, alpha]) do
      Operation.copy(joined, interpretation: VipsImage.interpretation(image))
    end
  end

  # libvips sharpens in LabS and converts back to the input interpretation, so a
  # float premultiplied 8-bit image would come back as uchar with its low-alpha
  # colours truncated. Sharpen it as 16-bit instead and scale back to float.
  defp sharpen_colour(image, sigma) do
    case wide_interpretation(image) do
      nil ->
        Image.sharpen(image, sigma: sigma)

      wide ->
        with {:ok, scaled} <- Operation.linear(image, [257.0], [0.0]),
             {:ok, ushort} <- Rounding.cast(scaled, :VIPS_FORMAT_USHORT),
             {:ok, ushort} <- Operation.copy(ushort, interpretation: wide),
             {:ok, sharpened} <- Image.sharpen(ushort, sigma: sigma),
             {:ok, float} <- Operation.linear(sharpened, [1 / 257], [0.0]) do
          Operation.copy(float, interpretation: VipsImage.interpretation(image))
        end
    end
  end

  defp wide_interpretation(image) do
    case {VipsImage.format(image), VipsImage.interpretation(image)} do
      {:VIPS_FORMAT_FLOAT, :VIPS_INTERPRETATION_sRGB} -> :VIPS_INTERPRETATION_RGB16
      {:VIPS_FORMAT_FLOAT, :VIPS_INTERPRETATION_B_W} -> :VIPS_INTERPRETATION_GREY16
      _other -> nil
    end
  end
end
