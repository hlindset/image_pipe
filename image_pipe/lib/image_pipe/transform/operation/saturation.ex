defmodule ImagePipe.Transform.Operation.Saturation do
  # Executable saturation adjustment operation.
  @moduledoc false

  import ImagePipe.Transform.State

  alias ImagePipe.Transform.State

  @enforce_keys [:value]
  defstruct [:value]

  @type t :: %__MODULE__{value: number()}

  # Workaround for `image` 1.3.0: `Image.saturation/2` sets aside one band past
  # the colors, and libvips rejects its 3-element vector when another is left,
  # as in a TIFF with alpha and an extra channel. Set one aside here too.
  def execute(%__MODULE__{value: value}, %State{} = state) do
    case Image.without_alpha_band(state.image, &Image.saturation(&1, value)) do
      {:ok, image} -> {:ok, set_image(state, image)}
      {:error, error} -> {:error, {__MODULE__, error}}
    end
  end
end
