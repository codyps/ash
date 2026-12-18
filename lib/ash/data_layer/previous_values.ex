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
    * `:changed_attributes` - the attributes whose value differs from the previous record, in
      the order the resource declares them. For an inserted record, every compared attribute.
    * `:changed?` - whether `:changed_attributes` is non-empty.

  Values are compared with the attribute type's own equality (`Ash.Type.equal?/3`). Every
  attribute counts, including those with an `update_default` such as `updated_at`: the metadata
  describes what the write did to the stored record. To ask whether particular attributes
  changed, use `Ash.Resource.changed?/2`.

  The `previous_fields` option limits which attributes `:previous_record` holds (see
  `previous_fields/1`). By default, it holds those the write returns (its `select`). The others are `%Ash.NotLoaded{}` in it. It does not limit what is
  compared: a data layer that does not return an attribute's previous value can still tell
  whether it changed, and pass that to `put_metadata/3` as `:changes`.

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

  @doc """
  The attributes whose previous values the changeset asks for (its `previous_fields` option), in
  the order the resource declares them. By default (`:selected`), those the write returns: the
  changeset's `select`, or all of them without one.
  """
  @spec previous_fields(Ash.Changeset.t()) :: [atom]
  def previous_fields(%{resource: resource, context: context} = changeset) do
    attributes = Enum.map(Ash.Resource.Info.attributes(resource), & &1.name)

    case context[:private][:previous_fields] do
      fields when fields in [nil, :selected] ->
        case Map.get(changeset, :select) do
          nil -> attributes
          select -> selected(resource, attributes, select)
        end

      # A bulk action's `select` option (see `Ash.Actions.Helpers.put_return_previous_context/1`).
      {:selected, select} ->
        selected(resource, attributes, select)

      :all ->
        attributes

      {:all_except, except} ->
        Enum.reject(attributes, &(&1 in List.wrap(except)))

      fields ->
        Enum.filter(attributes, &(&1 in List.wrap(fields)))
    end
  end

  # What a write with this `select` returns: those attributes, and the primary key.
  defp selected(resource, attributes, select) do
    select = List.wrap(select) ++ Ash.Resource.Info.primary_key(resource)
    Enum.filter(attributes, &(&1 in select))
  end

  @doc false
  # The first attribute named by a `previous_fields` option that the resource doesn't have.
  def unknown_field(resource, previous_fields) do
    fields =
      case previous_fields do
        fields when fields in [nil, :selected, :all] -> []
        {:all_except, fields} -> List.wrap(fields)
        fields -> List.wrap(fields)
      end

    Enum.find(fields, &is_nil(Ash.Resource.Info.attribute(resource, &1)))
  end

  @doc """
  Puts the previous-values metadata on `record`.

  `previous` is the record before the write, or `nil` if the write inserted it.

  ## Options

  - `:fields` - the attributes whose values both records hold, which are compared. Defaults to
    all of the resource's attributes.
  - `:changes` - for attributes whose previous value the data layer did not return, whether the
    write changed them: a map of attribute to boolean. These count as compared.
  - `:keep` - the attributes `:previous_record` holds (see `previous_fields/1`). The others are
    `%Ash.NotLoaded{}` in it. Defaults to all of them.
  """
  @spec put_metadata(Ash.Resource.Record.t(), Ash.Resource.Record.t() | nil, Keyword.t()) ::
          Ash.Resource.Record.t()
  def put_metadata(%resource{} = record, previous, opts \\ []) do
    fields = opts[:fields]
    changes = opts[:changes] || %{}

    # In the order the resource declares its attributes, whatever order `fields` is in.
    compared =
      for %{name: name} <- Ash.Resource.Info.attributes(resource),
          is_nil(fields) or name in fields or Map.has_key?(changes, name),
          do: name

    changed =
      case previous do
        nil ->
          compared

        previous ->
          Enum.filter(compared, fn field ->
            case Map.fetch(changes, field) do
              {:ok, changed?} ->
                changed?

              :error ->
                attribute = Ash.Resource.Info.attribute(resource, field)

                not Ash.Type.equal?(
                  attribute.type,
                  Map.get(previous, field),
                  Map.get(record, field)
                )
            end
          end)
      end

    previous =
      case previous do
        nil -> nil
        previous -> keep(%{previous | __metadata__: %{}}, opts[:keep])
      end

    record
    |> Ash.Resource.put_metadata(:previous_record, previous)
    |> Ash.Resource.put_metadata(:changed_attributes, changed)
    |> Ash.Resource.put_metadata(:changed?, changed != [])
  end

  @doc """
  Puts the previous-values metadata on a record the write left as it was, such as an upsert
  skipped by its condition: it is its own previous record, and nothing changed.

  Takes the `:keep` option of `put_metadata/3`.
  """
  @spec put_unchanged(Ash.Resource.Record.t(), Keyword.t()) :: Ash.Resource.Record.t()
  def put_unchanged(record, opts \\ []) do
    record
    |> Ash.Resource.put_metadata(
      :previous_record,
      keep(%{record | __metadata__: %{}}, opts[:keep])
    )
    |> Ash.Resource.put_metadata(:changed_attributes, [])
    |> Ash.Resource.put_metadata(:changed?, false)
  end

  defp keep(previous, nil), do: previous

  defp keep(%resource{} = previous, keep) do
    resource
    |> Ash.Resource.Info.attributes()
    |> Enum.reject(&(&1.name in keep))
    |> Enum.reduce(previous, fn %{name: name}, previous ->
      Map.put(previous, name, %Ash.NotLoaded{field: name, type: :attribute})
    end)
  end

  @doc """
  Hides, in the previous-values metadata, the attributes that field policies hid on `record`.

  Each attribute that is an `%Ash.ForbiddenField{}` on `record` becomes one in
  `:previous_record` too (unless it was not returned there), and is removed from
  `:changed_attributes`. `:changed?` is kept as it is. Records without previous-values metadata
  are returned as they are.
  """
  @spec restrict_to_visible(Ash.Resource.Record.t()) :: Ash.Resource.Record.t()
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
              case Map.get(previous, field) do
                %Ash.NotLoaded{} ->
                  previous

                _ ->
                  Map.put(previous, field, %Ash.ForbiddenField{field: field, type: :attribute})
              end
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
  Applies `put_metadata/3` or `put_unchanged/2` to an `{:ok, record}` result, when the changeset
  asks for previous values, keeping the attributes it asks for (`previous_fields/1`). Other
  results are returned as they are.
  """
  @spec maybe_put(term, Ash.Changeset.t(), :inserted | :unchanged | {:previous, term}) :: term
  def maybe_put({:ok, record}, changeset, how) do
    if requested?(changeset) do
      keep = previous_fields(changeset)

      case how do
        :inserted -> {:ok, put_metadata(record, nil, keep: keep)}
        :unchanged -> {:ok, put_unchanged(record, keep: keep)}
        {:previous, previous} -> {:ok, put_metadata(record, previous, keep: keep)}
      end
    else
      {:ok, record}
    end
  end

  def maybe_put(other, _changeset, _how), do: other
end
