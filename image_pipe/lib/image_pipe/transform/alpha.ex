defmodule ImagePipe.Transform.Alpha do
  # Adds an opaque alpha band at the full scale of the image's band format, as
  # a constant instead of the full-size alpha image `Image.add_alpha/2` joins.
  @moduledoc false

  alias Vix.Vips.Image, as: VipsImage
  alias Vix.Vips.Operation

  @spec ensure(VipsImage.t()) :: {:ok, VipsImage.t()} | {:error, term()}
  def ensure(image) do
    case Image.has_alpha?(image) do
      true -> {:ok, image}
      false -> Operation.bandjoin_const(image, [opaque(VipsImage.format(image))])
    end
  end

  @spec opaque(atom()) :: float()
  def opaque(:VIPS_FORMAT_USHORT), do: 65_535.0
  def opaque(format) when format in [:VIPS_FORMAT_FLOAT, :VIPS_FORMAT_DOUBLE], do: 1.0
  def opaque(_format), do: 255.0
end
