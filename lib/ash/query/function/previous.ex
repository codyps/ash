# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Query.Previous do
  @moduledoc """
  Refers to the value an attribute had *before* the write.

  Only valid in the expressions of a write's `returning` option, which the write evaluates on
  each record it returns. There, a bare field reference refers to the value after the write,
  while `previous(field)` refers to the value before it. For a record the write inserted,
  `previous(field)` is `nil`.

      Ash.update!(post, %{score: 9},
        returning: [jump: calc(abs(score - previous(score)), type: :integer)]
      )

  See `Ash.DataLayer.Returning`.
  """

  defstruct [:attribute, :resource]

  @doc false
  def new(%Ash.Query.Ref{attribute: %{name: name}, relationship_path: []}), do: new(name)

  def new(%Ash.Query.Ref{attribute: name, relationship_path: []}) when is_atom(name),
    do: new(name)

  def new(attribute) when is_atom(attribute) do
    %__MODULE__{attribute: attribute}
  end

  def new(other) do
    raise ArgumentError,
          "`previous/1` takes an attribute of the resource, like `previous(score)`. Got: #{inspect(other)}"
  end

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%{attribute: attribute}, opts) do
      concat([
        "previous(",
        to_doc(attribute, opts),
        ")"
      ])
    end
  end
end
