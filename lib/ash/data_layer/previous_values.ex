# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.DataLayer.PreviousValues do
  @moduledoc """
  Helpers for data layers that support `return_previous?` (the `:return_previous` feature).

  When an update or upsert is run with `return_previous?: true`, each of its changesets has
  `return_previous?: true` in its private context (see `requested?/1`), and the data layer puts
  this metadata on every record it returns:

    * `:previous_record` - the record as it was immediately before the write, or `nil` if the
      write inserted it.
    * `:changed_attributes` - the attributes whose value differs from the previous record. For
      an inserted record, every compared attribute.
    * `:changed?` - whether `:changed_attributes` is non-empty.

  Values are compared with the attribute type's own equality (`Ash.Type.equal?/3`). Attributes
  with an `update_default` (like `updated_at`) are never compared: otherwise every update would
  count as a change.

  Field policies apply to this metadata as they apply to the returned record: an attribute the
  actor can't read is an `%Ash.ForbiddenField{}` in `:previous_record` too, and is left out of
  `:changed_attributes`. `:changed?` still describes the whole write, so it is `true` when only a
  forbidden attribute changed. See `restrict_to_visible/1`.
  """

  @doc "Whether the changeset asks for its write's previous values."
  @spec requested?(Ash.Changeset.t() | term) :: boolean
  def requested?(%{context: context}) when is_map(context),
    do: context[:private][:return_previous?] == true

  def requested?(_), do: false

  @doc "The attributes left out of the comparison: those with an `update_default`."
  @spec ignored_attributes(Ash.Resource.t()) :: [atom]
  def ignored_attributes(resource) do
    resource
    |> Ash.Resource.Info.attributes()
    |> Enum.reject(&is_nil(&1.update_default))
    |> Enum.map(& &1.name)
  end

  @doc """
  Puts the previous-values metadata on `record`.

  `previous` is the record before the write, or `nil` if the write inserted it. `fields` are the
  attributes both records hold, and defaults to all of the resource's attributes.
  """
  @spec put_metadata(Ash.Resource.record(), Ash.Resource.record() | nil, [atom] | nil) ::
          Ash.Resource.record()
  def put_metadata(%resource{} = record, previous, fields \\ nil) do
    compared =
      (fields || Enum.map(Ash.Resource.Info.attributes(resource), & &1.name))
      |> Enum.filter(&Ash.Resource.Info.attribute(resource, &1))
      |> Kernel.--(ignored_attributes(resource))

    changed =
      case previous do
        nil ->
          compared

        previous ->
          Enum.reject(compared, fn field ->
            attribute = Ash.Resource.Info.attribute(resource, field)

            Ash.Type.equal?(attribute.type, Map.get(previous, field), Map.get(record, field))
          end)
      end

    previous =
      case previous do
        nil -> nil
        previous -> %{previous | __metadata__: %{}}
      end

    record
    |> Ash.Resource.put_metadata(:previous_record, previous)
    |> Ash.Resource.put_metadata(:changed_attributes, changed)
    |> Ash.Resource.put_metadata(:changed?, changed != [])
  end

  @doc """
  Puts the previous-values metadata on a record the write left as it was, such as an upsert
  skipped by its condition: it is its own previous record, and nothing changed.
  """
  @spec put_unchanged(Ash.Resource.record()) :: Ash.Resource.record()
  def put_unchanged(record) do
    record
    |> Ash.Resource.put_metadata(:previous_record, %{record | __metadata__: %{}})
    |> Ash.Resource.put_metadata(:changed_attributes, [])
    |> Ash.Resource.put_metadata(:changed?, false)
  end

  @doc """
  Hides, in the previous-values metadata, the attributes that field policies hid on `record`.

  Each attribute that is an `%Ash.ForbiddenField{}` on `record` becomes one in
  `:previous_record` too, and is removed from `:changed_attributes`. `:changed?` is kept as it
  is. Records without previous-values metadata are returned as they are.
  """
  @spec restrict_to_visible(Ash.Resource.record()) :: Ash.Resource.record()
  def restrict_to_visible(%_{__metadata__: %{changed_attributes: changed} = metadata} = record)
      when is_list(changed) do
    forbidden =
      for {field, %Ash.ForbiddenField{type: :attribute}} <- Map.from_struct(record), do: field

    if forbidden == [] do
      record
    else
      previous =
        case metadata[:previous_record] do
          %_{} = previous ->
            Enum.reduce(forbidden, previous, fn field, previous ->
              Map.put(previous, field, %Ash.ForbiddenField{field: field, type: :attribute})
            end)

          other ->
            other
        end

      record
      |> Ash.Resource.put_metadata(:previous_record, previous)
      |> Ash.Resource.put_metadata(:changed_attributes, changed -- forbidden)
    end
  end

  def restrict_to_visible(record), do: record

  @doc """
  Applies `put_metadata/3` or `put_unchanged/1` to an `{:ok, record}` result, when the changeset
  asks for previous values. Other results are returned as they are.
  """
  @spec maybe_put(term, Ash.Changeset.t(), :inserted | :unchanged | {:previous, term}) :: term
  def maybe_put({:ok, record}, changeset, how) do
    if requested?(changeset) do
      case how do
        :inserted -> {:ok, put_metadata(record, nil)}
        :unchanged -> {:ok, put_unchanged(record)}
        {:previous, previous} -> {:ok, put_metadata(record, previous)}
      end
    else
      {:ok, record}
    end
  end

  def maybe_put(other, _changeset, _how), do: other
end
