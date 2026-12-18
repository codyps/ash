# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Error.Invalid.InvalidReturning do
  @moduledoc "Used when an expression in a write's `returning` option can't be used."

  use Splode.Error, fields: [:resource, :name, :reason], class: :invalid

  def message(%{resource: resource, name: name, reason: reason}) do
    "Invalid `returning` expression #{inspect(name)} for #{inspect(resource)}: #{reason}"
  end
end
