# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.DataLayer.Returning do
  @moduledoc """
  Helpers for data layers that support a write's `returning` option (the `:returning` feature).

  `returning` names expressions for a write to evaluate on each record it returns:

      Ash.update!(post, %{score: 9},
        returning: [
          jump: calc(abs(score - previous(score)), type: :integer),
          title_changed?: expr(title != previous(title))
        ]
      )

      Ash.Resource.get_metadata(post, :returning)
      # => %{jump: 8, title_changed?: false}

  In these expressions a field refers to its value after the write, and `previous(field)` (see
  `Ash.Query.Previous`) to its value before it, which is `nil` for a record the write inserted.
  `calc(expression, type: type)` casts the result to an Ash type. Expressions can refer to the
  resource's attributes, but not to relationships, aggregates or calculations.

  It applies to updates and upserts, single and bulk, and to `Ash.update_many/4`. A data layer
  evaluates the expressions in the write itself where it can: AshPostgres computes them in the
  statement's `RETURNING` clause, so only their results are sent back. The ETS and Mnesia data
  layers evaluate them in memory. For a record the write left as it was (an update with no
  changes, or an upsert skipped by its condition), Ash evaluates them in Elixir, with
  `previous(field)` equal to `field`.

  A result that depends on an attribute the actor can't read (by field policies) is an
  `%Ash.ForbiddenField{}`.

  Each changeset of such a write has the expressions in its private context: `requested/1`
  returns them validated and hydrated, and a data layer puts their results on each record with
  `put/3`.
  """

  @type spec :: %{
          name: atom,
          expression: term,
          type: Ash.Type.t() | nil,
          constraints: Keyword.t(),
          attributes: [atom]
        }

  @doc "Whether the changeset asks for `returning` expressions."
  @spec requested?(Ash.Changeset.t() | term) :: boolean
  def requested?(%{context: context}) when is_map(context),
    do: context[:private][:returning] not in [nil, []]

  def requested?(_), do: false

  @doc """
  The changeset's `returning` expressions, validated and hydrated, in the order they were given.
  `[]` when there are none.
  """
  @spec requested(Ash.Changeset.t()) :: [spec]
  def requested(%{resource: resource, context: context} = changeset) do
    case context[:private][:returning] do
      returning when returning in [nil, []] ->
        []

      returning ->
        case normalize(resource, returning,
               actor: context[:private][:actor],
               tenant: changeset.tenant
             ) do
          {:ok, specs} -> specs
          {:error, error} -> raise error
        end
    end
  end

  @doc false
  # Validates and hydrates a `returning` option.
  def normalize(resource, returning, opts \\ []) do
    returning
    |> List.wrap()
    |> Enum.reduce_while({:ok, []}, fn {name, value}, {:ok, specs} ->
      case normalize_one(resource, name, value, opts) do
        {:ok, spec} -> {:cont, {:ok, [spec | specs]}}
        {:error, reason} -> {:halt, {:error, invalid(resource, name, reason)}}
      end
    end)
    |> case do
      {:ok, specs} -> {:ok, Enum.reverse(specs)}
      error -> error
    end
  end

  defp normalize_one(resource, name, value, opts) do
    with {:ok, expression, type, constraints} <- unwrap(value),
         expression =
           Ash.Expr.fill_template(expression, actor: opts[:actor], tenant: opts[:tenant]),
         {:ok, expression} <-
           Ash.Filter.hydrate_refs(expression, %{
             resource: resource,
             public?: false,
             previous?: true
           }),
         {:ok, attributes} <- attributes(expression) do
      {:ok,
       %{
         name: name,
         expression: expression,
         type: type,
         constraints: constraints,
         attributes: Enum.uniq(attributes)
       }}
    else
      {:error, error} when is_binary(error) -> {:error, error}
      {:error, error} -> {:error, Exception.message(Ash.Error.to_ash_error(error))}
    end
  end

  defp unwrap(%Ash.Query.Calculation{
         module: Ash.Resource.Calculation.Expression,
         opts: opts,
         type: type,
         constraints: constraints
       }) do
    {:ok, opts[:expr] || opts[:expression], type, constraints || []}
  end

  defp unwrap(%Ash.Query.Calculation{}),
    do: {:error, "only expression calculations (`calc/2`) can be used"}

  defp unwrap(expression), do: {:ok, expression, nil, []}

  # The attributes an expression reads, as itself or through `previous/1`. Relationships,
  # aggregates and calculations are rejected: a data layer evaluates these expressions in the
  # write, where only the written row is at hand.
  defp attributes(expression) do
    Ash.Filter.reduce(expression, {:ok, []}, fn
      _, {:error, _} = error ->
        {:halt, error}

      %Ash.Query.Previous{attribute: attribute}, {:ok, attributes} ->
        {:skip, {:ok, [attribute | attributes]}}

      %Ash.Query.Ref{relationship_path: [], attribute: %Ash.Resource.Attribute{name: name}},
      {:ok, attributes} ->
        {:skip, {:ok, [name | attributes]}}

      %Ash.Query.Ref{} = ref, _ ->
        {:halt,
         {:error,
          "only the resource's own attributes can be referenced, not #{inspect(ref)} (relationships, aggregates and calculations are not supported)"}}

      %struct{} = expression, _
      when struct in [Ash.Query.Exists, Ash.Query.Parent, Ash.Query.Aggregate] ->
        {:halt, {:error, "#{inspect(expression)} is not supported in `returning`"}}

      _, acc ->
        {:cont, acc}
    end)
  end

  defp invalid(resource, name, reason),
    do:
      Ash.Error.Invalid.InvalidReturning.exception(resource: resource, name: name, reason: reason)

  @doc """
  Evaluates `specs` (see `requested/1`) in Elixir on `record`, with `previous(field)` read from
  `previous` (the record before the write, or `nil` if the write inserted it). Returns a map of
  name to result, cast to each expression's type.
  """
  @spec evaluate(Ash.Resource.Record.t(), Ash.Resource.Record.t() | nil, [spec]) :: map
  def evaluate(%resource{} = record, previous, specs) do
    Map.new(specs, fn spec ->
      expression =
        Ash.Filter.map(spec.expression, fn
          %Ash.Query.Previous{attribute: attribute} ->
            if previous, do: Map.get(previous, attribute)

          other ->
            other
        end)

      case Ash.Expr.eval(expression, record: record, resource: resource) do
        {:ok, value} ->
          {spec.name, cast(spec, value, &Ash.Type.cast_input/3)}

        _ ->
          raise invalid(
                  resource,
                  spec.name,
                  "it could not be evaluated in Elixir, which is needed for a record the write left as it was, or on this data layer"
                )
      end
    end)
  end

  @doc "Casts results read from the data layer (a map of name to value) to each expression's type."
  @spec cast_stored([spec], map) :: map
  def cast_stored(specs, values) do
    Map.new(specs, fn spec ->
      {spec.name, cast(spec, Map.get(values, spec.name), &Ash.Type.cast_stored/3)}
    end)
  end

  defp cast(%{type: nil}, value, _cast), do: value
  defp cast(_spec, nil, _cast), do: nil

  defp cast(%{type: type, constraints: constraints} = spec, value, cast) do
    case cast.(type, value, constraints) do
      {:ok, value} ->
        value

      _ ->
        raise Ash.Error.Invalid.InvalidReturning.exception(
                name: spec.name,
                reason: "its result #{inspect(value)} is not a valid #{inspect(type)}"
              )
    end
  end

  @doc """
  Puts the results of `specs` (a map of name to value) on `record`, as its `:returning`
  metadata.
  """
  @spec put(Ash.Resource.Record.t(), [spec], map) :: Ash.Resource.Record.t()
  def put(record, specs, values) do
    record
    |> Ash.Resource.put_metadata(:returning, values)
    |> Map.update!(:__metadata__, fn metadata ->
      Map.update(
        metadata,
        :private,
        %{returning_attributes: Map.new(specs, &{&1.name, &1.attributes})},
        &Map.put(
          &1,
          :returning_attributes,
          Map.new(specs, fn spec -> {spec.name, spec.attributes} end)
        )
      )
    end)
  end

  @doc """
  Evaluates the changeset's `returning` expressions in Elixir and puts them on an `{:ok, record}`
  result, when it asks for any. `how` says what the record was before the write: `:inserted`
  (nothing), `:unchanged` (itself) or `{:previous, record}`. Other results are returned as they
  are.
  """
  @spec maybe_put(term, Ash.Changeset.t(), :inserted | :unchanged | {:previous, term}) :: term
  def maybe_put({:ok, record}, changeset, how) do
    case requested(changeset) do
      [] ->
        {:ok, record}

      specs ->
        previous =
          case how do
            :inserted -> nil
            :unchanged -> record
            {:previous, previous} -> previous
          end

        {:ok, put(record, specs, evaluate(record, previous, specs))}
    end
  end

  def maybe_put(other, _changeset, _how), do: other

  @doc """
  Hides each `returning` result that reads an attribute field policies hid on `record` (an
  `%Ash.ForbiddenField{}` there), as an `%Ash.ForbiddenField{}`.
  """
  @spec restrict_to_visible(Ash.Resource.Record.t()) :: Ash.Resource.Record.t()
  def restrict_to_visible(
        %_{__metadata__: %{returning: values, private: %{returning_attributes: attributes}}} =
          record
      )
      when is_map(values) do
    forbidden =
      for {field, %Ash.ForbiddenField{type: :attribute}} <- Map.from_struct(record),
          into: MapSet.new(),
          do: field

    if Enum.empty?(forbidden) do
      record
    else
      values =
        Map.new(values, fn {name, value} ->
          if Enum.any?(Map.get(attributes, name, []), &MapSet.member?(forbidden, &1)) do
            {name, %Ash.ForbiddenField{field: name, type: :calculation}}
          else
            {name, value}
          end
        end)

      Ash.Resource.put_metadata(record, :returning, values)
    end
  end

  def restrict_to_visible(record), do: record
end
