# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Error.Invalid.ReturnPreviousNotSupported do
  @moduledoc "Used when `return_previous?: true` is given for a resource whose data layer can't report previous values."

  use Splode.Error, fields: [:resource], class: :invalid

  def message(%{resource: resource}) do
    "The data layer for #{inspect(resource)} does not support `return_previous?`"
  end
end
