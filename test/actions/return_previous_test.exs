# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Test.Actions.ReturnPrevious.Cases do
  @moduledoc false
  # The same cases, run against each data layer that supports `return_previous?`.
  import ExUnit.Assertions
  require Ash.Expr

  def meta(record) do
    {Ash.Resource.get_metadata(record, :changed?),
     Ash.Resource.get_metadata(record, :changed_attributes),
     Ash.Resource.get_metadata(record, :previous_record)}
  end

  def create!(resource, attrs) do
    resource
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!()
  end

  def upsert!(resource, attrs, opts \\ []) do
    resource
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(
      Keyword.merge(
        [upsert?: true, upsert_fields: [:title, :score], return_previous?: true],
        opts
      )
    )
  end

  # Lets timestamps taken before and after differ.
  def tick, do: Process.sleep(2)

  def upsert_insert(resource) do
    post = upsert!(resource, %{id: Ash.UUID.generate(), title: "a", score: 1})

    # An insert changes every attribute.
    assert {true, [:id, :title, :score, :inserted_at, :updated_at], nil} = meta(post)
  end

  def upsert_update(resource) do
    post = create!(resource, %{title: "a", score: 1})
    tick()

    updated = upsert!(resource, %{id: post.id, title: "a", score: 2})

    assert {true, [:score, :updated_at], previous} = meta(updated)
    assert previous.score == 1
    assert previous.title == "a"
    assert Ash.Resource.get_metadata(previous, :previous_record) == nil
  end

  def upsert_same_values(resource) do
    post = create!(resource, %{title: "a", score: 1})
    tick()

    updated = upsert!(resource, %{id: post.id, title: "a", score: 1})

    # A plain upsert writes `updated_at` even though nothing else changed, but that is not
    # counted as a change.
    assert DateTime.after?(updated.updated_at, post.updated_at)
    # The row was rewritten, so `updated_at` changed, but nothing else did.
    assert {true, [:updated_at], %{score: 1}} = meta(updated)
    assert Ash.Resource.changed?(updated)
    refute Ash.Resource.changed?(updated, except: [:updated_at])
    refute Ash.Resource.changed?(updated, only: [:title, :score])
  end

  def update(resource) do
    post = create!(resource, %{title: "a", score: 1})

    updated =
      post
      |> Ash.Changeset.for_update(:update, %{title: "b"})
      |> Ash.update!(return_previous?: true)

    assert {true, [:title, :updated_at], %{title: "a", score: 1}} = meta(updated)
    assert Ash.Resource.changed?(updated, except: [:updated_at])
    assert Ash.Resource.changed?(updated, only: [:title])
    refute Ash.Resource.changed?(updated, only: [:score])
  end

  def update_same_values(resource) do
    post = create!(resource, %{title: "a", score: 1})
    tick()

    updated =
      post
      |> Ash.Changeset.for_update(:update, %{title: "a"})
      |> Ash.update!(return_previous?: true)

    assert {false, [], %{title: "a"}} = meta(updated)
    assert updated.updated_at == post.updated_at
  end

  def bulk_update(resource) do
    post = create!(resource, %{title: "a", score: 1})
    other = create!(resource, %{title: "z", score: 2})

    %Ash.BulkResult{records: records, status: :success} =
      Ash.bulk_update!([post, other], :update, %{score: 2},
        return_records?: true,
        return_previous?: true
      )

    by_id = Map.new(records, &{&1.id, &1})

    assert {true, [:score, :updated_at], %{score: 1}} = meta(by_id[post.id])
    assert {false, [], %{score: 2}} = meta(by_id[other.id])
  end

  def bulk_upsert(resource) do
    existing = create!(resource, %{title: "a", score: 1})
    new_id = Ash.UUID.generate()

    %Ash.BulkResult{records: records, status: :success} =
      Ash.bulk_create!(
        [%{id: existing.id, title: "a2", score: 1}, %{id: new_id, title: "n", score: 1}],
        resource,
        :create,
        upsert?: true,
        upsert_fields: [:title, :score],
        return_records?: true,
        return_previous?: true
      )

    by_id = Map.new(records, &{&1.id, &1})

    assert {true, [:title, :updated_at], %{title: "a"}} = meta(by_id[existing.id])
    assert {true, _, nil} = meta(by_id[new_id])
  end

  # Only touching `updated_at` when the upsert changes something: an `upsert_condition` that
  # compares every upserted field to the incoming value (`is_distinct_from` is `nil`-safe) skips
  # the upsert, `updated_at` included, when nothing would change.
  def upsert_touches_updated_at_only_on_change(resource) do
    post = create!(resource, %{title: "a", score: 1})
    tick()

    upsert_if_changed = fn attrs ->
      upsert!(resource, attrs,
        upsert_condition:
          Ash.Expr.expr(
            is_distinct_from(title, upsert_conflict(:title)) or
              is_distinct_from(score, upsert_conflict(:score))
          ),
        return_skipped_upsert?: true
      )
    end

    unchanged = upsert_if_changed.(%{id: post.id, title: "a", score: 1})

    assert Ash.Resource.get_metadata(unchanged, :upsert_skipped)
    assert unchanged.updated_at == post.updated_at
    assert {false, [], %{score: 1}} = meta(unchanged)

    tick()
    changed = upsert_if_changed.(%{id: post.id, title: "a", score: nil})

    refute Ash.Resource.get_metadata(changed, :upsert_skipped)
    assert DateTime.after?(changed.updated_at, post.updated_at)
    assert {true, [:score, :updated_at], %{score: 1}} = meta(changed)
  end

  # `previous_fields` limits what the previous record holds, not what is compared.
  def previous_fields_list(resource) do
    post = create!(resource, %{title: "a", score: 1})
    tick()

    updated =
      post
      |> Ash.Changeset.for_update(:update, %{title: "b", score: 2})
      |> Ash.update!(return_previous?: true, previous_fields: [:title])

    assert {true, [:title, :score, :updated_at], previous} = meta(updated)
    assert previous.title == "a"
    assert %Ash.NotLoaded{field: :score, type: :attribute} = previous.score
    assert %Ash.NotLoaded{field: :updated_at} = previous.updated_at
    assert %Ash.NotLoaded{field: :id} = previous.id
  end

  def previous_fields_all_except(resource) do
    post = create!(resource, %{title: "a", score: 1})
    tick()

    upserted =
      upsert!(resource, %{id: post.id, title: "a", score: 2},
        previous_fields: {:all_except, [:updated_at, :inserted_at]}
      )

    assert {true, [:score, :updated_at], previous} = meta(upserted)
    assert %{id: id, title: "a", score: 1} = previous
    assert id == post.id
    assert %Ash.NotLoaded{} = previous.updated_at
    assert %Ash.NotLoaded{} = previous.inserted_at
  end

  # `previous_fields: []` reports only whether, and what, the write changed.
  def changed_only(resource) do
    post = create!(resource, %{title: "a", score: 1})

    updated =
      post
      |> Ash.Changeset.for_update(:update, %{score: 2})
      |> Ash.update!(return_previous?: true, previous_fields: [])

    assert Ash.Resource.get_metadata(updated, :changed?)
    assert :score in Ash.Resource.get_metadata(updated, :changed_attributes)
    previous = Ash.Resource.get_metadata(updated, :previous_record)
    assert %Ash.NotLoaded{} = previous.score
    assert %Ash.NotLoaded{} = previous.id
  end

  # `select` limits what is returned, not what is compared.
  def changed_with_select(resource) do
    post = create!(resource, %{title: "a", score: 1})

    updated =
      post
      |> Ash.Changeset.for_update(:update, %{title: "b"})
      |> Ash.Changeset.select([:id])
      |> Ash.update!(return_previous?: true, previous_fields: [])

    assert Ash.Resource.get_metadata(updated, :changed?)
    assert :title in Ash.Resource.get_metadata(updated, :changed_attributes)
    refute :score in Ash.Resource.get_metadata(updated, :changed_attributes)

    # Mnesia writes back the whole record it is given, so not one loaded with `select`.
    same =
      resource
      |> Ash.get!(post.id)
      |> Ash.Changeset.for_update(:update, %{score: 1})
      |> Ash.Changeset.select([:id])
      |> Ash.update!(return_previous?: true)

    refute :score in Ash.Resource.get_metadata(same, :changed_attributes)
    refute :title in Ash.Resource.get_metadata(same, :changed_attributes)

    %Ash.BulkResult{records: [bulk], status: :success} =
      Ash.bulk_update!([Ash.get!(resource, post.id)], :update, %{score: 5},
        select: [:id],
        return_records?: true,
        return_previous?: true,
        previous_fields: []
      )

    assert Ash.Resource.get_metadata(bulk, :changed_attributes) |> Enum.member?(:score)
    refute :title in Ash.Resource.get_metadata(bulk, :changed_attributes)

    upserted =
      resource
      |> Ash.Changeset.for_create(:create, %{id: post.id, title: "c", score: 5})
      |> Ash.Changeset.select([:id])
      |> Ash.create!(
        upsert?: true,
        upsert_fields: [:title, :score],
        return_previous?: true,
        previous_fields: []
      )

    changed = Ash.Resource.get_metadata(upserted, :changed_attributes)
    assert :title in changed
    refute :score in changed
  end

  # By default (`:selected`), the previous record holds what the write returns.
  def previous_fields_selected(resource) do
    post = create!(resource, %{title: "a", score: 1})

    updated =
      post
      |> Ash.Changeset.for_update(:update, %{title: "b"})
      |> Ash.Changeset.select([:id, :score])
      |> Ash.update!(return_previous?: true)

    previous = Ash.Resource.get_metadata(updated, :previous_record)
    assert previous.score == 1
    assert previous.id == post.id
    assert %Ash.NotLoaded{} = previous.title
    assert :title in Ash.Resource.get_metadata(updated, :changed_attributes)

    # The primary key is always returned, so it is in the previous record too.
    updated =
      resource
      |> Ash.get!(post.id)
      |> Ash.Changeset.for_update(:update, %{score: 2})
      |> Ash.Changeset.select([:score])
      |> Ash.update!(return_previous?: true)

    previous = Ash.Resource.get_metadata(updated, :previous_record)
    assert previous.id == post.id
    assert previous.score == 1
    assert %Ash.NotLoaded{} = previous.title

    for previous_fields <- [:all, [:title]] do
      updated =
        resource
        |> Ash.get!(post.id)
        |> Ash.Changeset.for_update(:update, %{title: "c"})
        |> Ash.Changeset.select([:id])
        |> Ash.update!(return_previous?: true, previous_fields: previous_fields)

      previous = Ash.Resource.get_metadata(updated, :previous_record)
      assert previous.title == "b"
      assert [:title | _] = Ash.Resource.get_metadata(updated, :changed_attributes)

      resource
      |> Ash.get!(post.id)
      |> Ash.Changeset.for_update(:update, %{title: "b"})
      |> Ash.update!()
    end

    %Ash.BulkResult{records: [bulk], status: :success} =
      Ash.bulk_update!([Ash.get!(resource, post.id)], :update, %{title: "d"},
        select: [:id],
        return_records?: true,
        return_previous?: true,
        previous_fields: :selected
      )

    previous = Ash.Resource.get_metadata(bulk, :previous_record)
    assert previous.id == post.id
    assert %Ash.NotLoaded{} = previous.title
    assert :title in Ash.Resource.get_metadata(bulk, :changed_attributes)
  end

  def previous_fields_unchanged(resource) do
    post = create!(resource, %{title: "a", score: 1})

    updated =
      post
      |> Ash.Changeset.for_update(:update, %{title: "a"})
      |> Ash.update!(return_previous?: true, previous_fields: [:score])

    assert {false, [], %{score: 1, title: %Ash.NotLoaded{}}} = meta(updated)

    skipped =
      upsert!(resource, %{id: post.id, title: "a", score: 1},
        upsert_condition: Ash.Expr.expr(false),
        return_skipped_upsert?: true,
        previous_fields: [:score]
      )

    assert Ash.Resource.get_metadata(skipped, :upsert_skipped)
    assert {false, [], %{score: 1, title: %Ash.NotLoaded{}}} = meta(skipped)
  end

  def previous_fields_bulk(resource) do
    post = create!(resource, %{title: "a", score: 1})
    tick()

    %Ash.BulkResult{records: [updated], status: :success} =
      Ash.bulk_update!([post], :update, %{score: 2},
        return_records?: true,
        return_previous?: true,
        previous_fields: [:title]
      )

    assert {true, [:score, :updated_at], %{title: "a", score: %Ash.NotLoaded{}}} = meta(updated)

    %Ash.BulkResult{records: [upserted], status: :success} =
      Ash.bulk_create!([%{id: post.id, title: "b", score: 2}], resource, :create,
        upsert?: true,
        upsert_fields: [:title, :score],
        return_records?: true,
        return_previous?: true,
        previous_fields: [:score]
      )

    assert {true, [:title, :updated_at], %{score: 2, title: %Ash.NotLoaded{}}} = meta(upserted)
  end

  def update_many(resource) do
    post = create!(resource, %{title: "a", score: 1})
    other = create!(resource, %{title: "z", score: 2})
    tick()

    %Ash.BulkResult{records: records, status: :success} =
      Ash.update_many!([{post, %{score: 2}}, {other, %{title: "z"}}], resource, :update,
        strategy: [:atomic_batches, :stream],
        return_records?: true,
        return_previous?: true,
        previous_fields: [:score]
      )

    by_id = Map.new(records, &{&1.id, &1})

    assert {true, [:score, :updated_at], %{score: 1, title: %Ash.NotLoaded{}}} =
             meta(by_id[post.id])

    assert {false, [], %{score: 2, title: %Ash.NotLoaded{}}} = meta(by_id[other.id])

    assert %Ash.BulkResult{status: :error, errors: [%Ash.Error.Invalid{} = error]} =
             Ash.update_many([{post, %{score: 3}}], resource, :update,
               return_records?: true,
               return_previous?: true,
               previous_fields: [:nope]
             )

    assert Exception.message(error) =~ "No such attribute nope"
    assert Ash.get!(resource, post.id).score == 2
  end

  # `returning` evaluates expressions over the written record, with `previous(field)` the value
  # before the write.
  def returning_exprs do
    [
      jump: Ash.Expr.calc(score - previous(score), type: :integer),
      title_changed?: Ash.Expr.expr(title != previous(title)),
      inserted?: Ash.Expr.expr(is_nil(previous(id)))
    ]
  end

  def returned(record), do: Ash.Resource.get_metadata(record, :returning)

  def returning_update(resource) do
    post = create!(resource, %{title: "a", score: 1})

    updated =
      post
      |> Ash.Changeset.for_update(:update, %{score: 9})
      |> Ash.update!(returning: returning_exprs())

    assert returned(updated) == %{jump: 8, title_changed?: false, inserted?: false}
    # Independent of `return_previous?`.
    assert Ash.Resource.get_metadata(updated, :previous_record) == nil
  end

  def returning_upsert(resource) do
    post = create!(resource, %{title: "a", score: 1})

    updated =
      upsert!(resource, %{id: post.id, title: "b", score: 4}, returning: returning_exprs())

    assert returned(updated) == %{jump: 3, title_changed?: true, inserted?: false}

    inserted =
      upsert!(resource, %{id: Ash.UUID.generate(), title: "n", score: 2},
        returning: returning_exprs()
      )

    assert %{jump: nil, inserted?: true} = returned(inserted)
  end

  def returning_unchanged(resource) do
    post = create!(resource, %{title: "a", score: 1})

    updated =
      post
      |> Ash.Changeset.for_update(:update, %{title: "a"})
      |> Ash.update!(returning: returning_exprs())

    assert returned(updated) == %{jump: 0, title_changed?: false, inserted?: false}

    skipped =
      upsert!(resource, %{id: post.id, title: "a", score: 5},
        upsert_condition: Ash.Expr.expr(false),
        return_skipped_upsert?: true,
        returning: returning_exprs()
      )

    assert Ash.Resource.get_metadata(skipped, :upsert_skipped)
    assert returned(skipped) == %{jump: 0, title_changed?: false, inserted?: false}
  end

  def returning_bulk(resource) do
    post = create!(resource, %{title: "a", score: 1})
    other = create!(resource, %{title: "z", score: 10})

    %Ash.BulkResult{records: records, status: :success} =
      Ash.bulk_update!([post, other], :update, %{score: 3},
        return_records?: true,
        returning: returning_exprs()
      )

    by_id = Map.new(records, &{&1.id, &1})
    assert %{jump: 2} = returned(by_id[post.id])
    assert %{jump: -7} = returned(by_id[other.id])

    %Ash.BulkResult{records: [upserted], status: :success} =
      Ash.bulk_create!([%{id: post.id, title: "b", score: 4}], resource, :create,
        upsert?: true,
        upsert_fields: [:title, :score],
        return_records?: true,
        returning: returning_exprs()
      )

    assert returned(upserted) == %{jump: 1, title_changed?: true, inserted?: false}

    # Fresh records: Mnesia writes back the whole record it is given.
    post = Ash.get!(resource, post.id)
    other = Ash.get!(resource, other.id)

    %Ash.BulkResult{records: records, status: :success} =
      Ash.update_many!([{post, %{score: 14}}, {other, %{title: "y"}}], resource, :update,
        strategy: [:atomic_batches, :stream],
        return_records?: true,
        returning: returning_exprs()
      )

    by_id = Map.new(records, &{&1.id, &1})
    assert %{jump: 10, title_changed?: false} = returned(by_id[post.id])
    assert %{jump: 0, title_changed?: true} = returned(by_id[other.id])
  end

  def returning_invalid(resource) do
    post = create!(resource, %{title: "a", score: 1})

    for {returning, message} <- [
          {[x: Ash.Expr.expr(previous(nope))], ~r/no such attribute/},
          {[x: Ash.Expr.expr(nope + 1)], ~r/Invalid `returning` expression :x/}
        ] do
      assert {:error, %Ash.Error.Invalid{} = error} =
               post
               |> Ash.Changeset.for_update(:update, %{score: 2})
               |> Ash.update(returning: returning)

      assert Exception.message(error) =~ message
    end

    assert Ash.get!(resource, post.id).score == 1

    # `previous/1` means nothing outside a write's `returning`.
    require Ash.Query

    assert {:error, error} =
             resource
             |> Ash.Query.filter(previous(score) == 1)
             |> Ash.read()

    assert Exception.message(error) =~ "can only be used in the `returning` expressions"
  end

  def previous_fields_unknown(resource) do
    post = create!(resource, %{title: "a", score: 1})

    assert {:error,
            %Ash.Error.Invalid{errors: [%Ash.Error.Query.NoSuchAttribute{attribute: :nope}]}} =
             post
             |> Ash.Changeset.for_update(:update, %{title: "b"})
             |> Ash.update(return_previous?: true, previous_fields: [:nope])

    assert {:error,
            %Ash.Error.Invalid{errors: [%Ash.Error.Query.NoSuchAttribute{attribute: :nope}]}} =
             resource
             |> Ash.Changeset.for_create(:create, %{id: post.id, title: "b"})
             |> Ash.create(
               upsert?: true,
               return_previous?: true,
               previous_fields: {:all_except, [:nope]}
             )

    assert_raise Ash.Error.Invalid, ~r/No such attribute nope/, fn ->
      Ash.bulk_update!([post], :update, %{title: "b"},
        return_records?: true,
        return_previous?: true,
        previous_fields: [:nope]
      )
    end

    assert Ash.get!(resource, post.id).title == "a"
  end
end

defmodule Ash.Test.Actions.ReturnPreviousTest do
  @moduledoc false
  use ExUnit.Case, async: true

  import Ash.Test.Actions.ReturnPrevious.Cases
  alias Ash.Test.Domain, as: Domain
  require Ash.Expr
  require Ash.Query

  defmodule Post do
    @moduledoc false
    use Ash.Resource, domain: Domain, data_layer: Ash.DataLayer.Ets

    ets do
      private? true
    end

    actions do
      default_accept :*
      defaults [:read, :destroy, create: :*, update: :*]

      update :update_atomically do
        accept [:score]
        require_atomic? true
      end
    end

    attributes do
      uuid_primary_key :id, writable?: true
      attribute :title, :string, public?: true
      attribute :score, :integer, public?: true
      timestamps()
    end
  end

  test "upsert that inserts", do: upsert_insert(Post)
  test "upsert that updates", do: upsert_update(Post)
  test "upsert with the same values", do: upsert_same_values(Post)
  test "update", do: update(Post)
  test "update with the same values", do: update_same_values(Post)
  test "bulk update", do: bulk_update(Post)
  test "bulk upsert", do: bulk_upsert(Post)

  test "upsert that only touches updated_at on change",
    do: upsert_touches_updated_at_only_on_change(Post)

  test "previous_fields with a list", do: previous_fields_list(Post)
  test "previous_fields with all_except", do: previous_fields_all_except(Post)
  test "previous_fields on writes that change nothing", do: previous_fields_unchanged(Post)
  test "previous_fields: [] reports only what changed", do: changed_only(Post)
  test "select doesn't limit what is compared", do: changed_with_select(Post)
  test "previous_fields defaults to what the write returns", do: previous_fields_selected(Post)
  test "previous_fields on bulk writes", do: previous_fields_bulk(Post)
  test "previous_fields with an unknown attribute", do: previous_fields_unknown(Post)
  test "update_many", do: update_many(Post)
  test "returning on an update", do: returning_update(Post)
  test "returning on an upsert", do: returning_upsert(Post)
  test "returning on writes that change nothing", do: returning_unchanged(Post)
  test "returning on bulk writes", do: returning_bulk(Post)
  test "invalid returning expressions", do: returning_invalid(Post)

  test "an atomic update reports the value it replaced" do
    post = create!(Post, %{title: "a", score: 1})

    updated =
      post
      |> Ash.Changeset.new()
      |> Ash.Changeset.atomic_update(:score, Ash.Expr.expr(score + 10))
      |> Ash.Changeset.for_update(:update_atomically, %{})
      |> Ash.update!(return_previous?: true)

    assert updated.score == 11
    assert {true, [:score, :updated_at], %{score: 1}} = meta(updated)
  end

  test "an atomic update of a query reports per record" do
    post = create!(Post, %{title: "a", score: 1})
    other = create!(Post, %{title: "z", score: 2})

    %Ash.BulkResult{records: records} =
      Ash.bulk_update!(Post, :update_atomically, %{score: 2},
        strategy: :atomic,
        return_records?: true,
        return_previous?: true
      )

    by_id = Map.new(records, &{&1.id, &1})

    assert {true, [:score, :updated_at], %{score: 1}} = meta(by_id[post.id])
    assert {false, [], %{score: 2}} = meta(by_id[other.id])
  end

  test "without the option, no metadata is returned" do
    post = create!(Post, %{title: "a"})

    updated =
      post
      |> Ash.Changeset.for_update(:update, %{title: "b"})
      |> Ash.update!()

    assert {nil, nil, nil} = meta(updated)
  end

  describe "Ash.Resource.changed?/2" do
    test "is nil without previous-values metadata" do
      post = create!(Post, %{title: "a"})

      assert Ash.Resource.changed?(post) == nil
      assert Ash.Resource.changed?(post, except: [:updated_at]) == nil
    end

    test "rejects only and except together" do
      assert_raise ArgumentError, ~r/`only` or `except`/, fn ->
        Ash.Resource.changed?(%Post{}, only: [:title], except: [:updated_at])
      end
    end
  end

  defmodule SecretPost do
    @moduledoc false
    use Ash.Resource,
      domain: Domain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer]

    ets do
      private? true
    end

    policies do
      policy always() do
        authorize_if always()
      end
    end

    field_policies do
      field_policy :secret do
        authorize_if actor_attribute_equals(:admin?, true)
      end

      field_policy :* do
        authorize_if always()
      end
    end

    actions do
      default_accept :*
      defaults [:read, :destroy, create: :*, update: :*]

      update :update_atomically do
        accept [:title, :secret]
        require_atomic? true
      end
    end

    attributes do
      uuid_primary_key :id, writable?: true
      attribute :title, :string, public?: true
      attribute :secret, :string, public?: true
    end
  end

  describe "field policies" do
    @user %{admin?: false}
    @admin %{admin?: true}

    defp secret_post do
      SecretPost
      |> Ash.Changeset.for_create(:create, %{title: "a", secret: "s1"})
      |> Ash.create!(authorize?: false)
    end

    # The previous record shows exactly what the returned record shows, and the changed
    # attributes leave out the fields the actor can't read. `changed?` describes the write.
    defp assert_secret_hidden(record) do
      assert %Ash.ForbiddenField{field: :secret} = record.secret

      assert {true, [:title], previous} = meta(record)
      assert previous.title == "a"
      assert %Ash.ForbiddenField{field: :secret} = previous.secret
    end

    defp assert_secret_visible(record) do
      assert record.secret == "s2"
      assert {true, changed, previous} = meta(record)
      assert Enum.sort(changed) == [:secret, :title]
      assert previous.secret == "s1"
    end

    test "an update hides forbidden fields of the previous record" do
      post = secret_post()

      post
      |> Ash.Changeset.for_update(:update, %{title: "b", secret: "s2"}, actor: @user)
      |> Ash.update!(return_previous?: true)
      |> assert_secret_hidden()
    end

    test "an atomic update hides forbidden fields of the previous record" do
      post = secret_post()

      post
      |> Ash.Changeset.for_update(:update_atomically, %{title: "b", secret: "s2"}, actor: @user)
      |> Ash.update!(return_previous?: true)
      |> assert_secret_hidden()
    end

    test "an upsert hides forbidden fields of the previous record" do
      post = secret_post()

      SecretPost
      |> Ash.Changeset.for_create(:create, %{id: post.id, title: "b", secret: "s2"}, actor: @user)
      |> Ash.create!(upsert?: true, upsert_fields: [:title, :secret], return_previous?: true)
      |> assert_secret_hidden()
    end

    test "bulk updates hide forbidden fields of previous records" do
      post = secret_post()

      %Ash.BulkResult{records: [record]} =
        Ash.bulk_update!([post], :update, %{title: "b", secret: "s2"},
          actor: @user,
          return_records?: true,
          return_previous?: true
        )

      assert_secret_hidden(record)

      post = secret_post()

      %Ash.BulkResult{records: [record]} =
        SecretPost
        |> Ash.Query.filter(id == ^post.id)
        |> Ash.bulk_update!(:update_atomically, %{title: "b", secret: "s2"},
          actor: @user,
          strategy: :atomic,
          return_records?: true,
          return_previous?: true
        )

      assert_secret_hidden(record)
    end

    test "bulk upserts hide forbidden fields of previous records" do
      post = secret_post()

      %Ash.BulkResult{records: [record]} =
        Ash.bulk_create!([%{id: post.id, title: "b", secret: "s2"}], SecretPost, :create,
          actor: @user,
          upsert?: true,
          upsert_fields: [:title, :secret],
          return_records?: true,
          return_previous?: true
        )

      assert_secret_hidden(record)
    end

    test "an actor who can read the field sees its previous value" do
      post = secret_post()

      post
      |> Ash.Changeset.for_update(:update, %{title: "b", secret: "s2"}, actor: @admin)
      |> Ash.update!(return_previous?: true)
      |> assert_secret_visible()
    end

    test "without authorization, every field is shown" do
      post = secret_post()

      post
      |> Ash.Changeset.for_update(:update, %{title: "b", secret: "s2"})
      |> Ash.update!(return_previous?: true, authorize?: false)
      |> assert_secret_visible()
    end

    test "a forbidden field that was not asked for stays not loaded" do
      post = secret_post()

      record =
        post
        |> Ash.Changeset.for_update(:update, %{title: "b", secret: "s2"}, actor: @user)
        |> Ash.update!(return_previous?: true, previous_fields: [:title])

      assert {true, [:title], previous} = meta(record)
      assert previous.title == "a"
      assert %Ash.NotLoaded{field: :secret} = previous.secret
    end

    test "a returning result that reads a forbidden field is forbidden" do
      post = secret_post()

      record =
        post
        |> Ash.Changeset.for_update(:update, %{title: "b", secret: "s2"}, actor: @user)
        |> Ash.update!(
          returning: [
            secret_changed?: Ash.Expr.expr(secret != previous(secret)),
            title_changed?: Ash.Expr.expr(title != previous(title))
          ]
        )

      assert %{
               secret_changed?: %Ash.ForbiddenField{field: :secret_changed?},
               title_changed?: true
             } = Ash.Resource.get_metadata(record, :returning)

      admin_record =
        record
        |> Ash.Changeset.for_update(:update, %{secret: "s3"}, actor: @admin)
        |> Ash.update!(returning: [secret_changed?: Ash.Expr.expr(secret != previous(secret))])

      assert %{secret_changed?: true} = Ash.Resource.get_metadata(admin_record, :returning)
    end

    test "a change to only a forbidden field still counts as a change, without naming it" do
      post = secret_post()

      record =
        post
        |> Ash.Changeset.for_update(:update, %{secret: "s2"}, actor: @user)
        |> Ash.update!(return_previous?: true)

      assert {true, [], %{secret: %Ash.ForbiddenField{}}} = meta(record)
    end
  end

  describe "unsupported resources" do
    alias Ash.Test.Temporal.EtsVersioned

    test "the ETS data layer supports it, except for temporal resources" do
      assert Ash.DataLayer.data_layer_can?(Post, :return_previous)
      refute Ash.DataLayer.data_layer_can?(EtsVersioned, :return_previous)
    end

    test "returning is an error on temporal resources, before anything is written" do
      refute Ash.DataLayer.data_layer_can?(EtsVersioned, :returning)

      assert {:error,
              %Ash.Error.Invalid{
                errors: [%Ash.Error.Invalid.ReturningNotSupported{resource: EtsVersioned}]
              }} =
               EtsVersioned
               |> Ash.Changeset.for_create(:create, %{name: "a"})
               |> Ash.create(upsert?: true, returning: [n: Ash.Expr.expr(name)])

      assert [] = Ash.read!(EtsVersioned)
    end

    test "asking for it is an error, before anything is written" do
      assert {:error,
              %Ash.Error.Invalid{
                errors: [%Ash.Error.Invalid.ReturnPreviousNotSupported{resource: EtsVersioned}]
              }} =
               EtsVersioned
               |> Ash.Changeset.for_create(:create, %{name: "a"})
               |> Ash.create(upsert?: true, return_previous?: true)

      assert_raise Ash.Error.Invalid, ~r/does not support `return_previous\?`/, fn ->
        Ash.bulk_update(EtsVersioned, :update, %{name: "e"}, return_previous?: true)
      end

      assert [] = Ash.read!(EtsVersioned)
    end
  end

  test "it is passed in the changeset's private context" do
    opts = Ash.Actions.Helpers.put_return_previous_context(return_previous?: true)
    assert opts[:context] == %{private: %{return_previous?: true}}

    opts =
      Ash.Actions.Helpers.put_return_previous_context(
        return_previous?: true,
        context: %{private: %{other: 1}, shared: %{a: 1}}
      )

    assert opts[:context] == %{private: %{other: 1, return_previous?: true}, shared: %{a: 1}}

    assert Ash.Actions.Helpers.put_return_previous_context(return_previous?: false) ==
             [return_previous?: false]
  end
end

defmodule Ash.Test.Actions.ReturnPreviousMnesiaTest do
  @moduledoc false
  # Mnesia is global, so these don't run concurrently.
  use ExUnit.Case, async: false

  import Ash.Test.Actions.ReturnPrevious.Cases
  import ExUnit.CaptureLog
  alias Ash.Test.Domain, as: Domain

  defmodule Post do
    @moduledoc false
    use Ash.Resource, domain: Domain, data_layer: Ash.DataLayer.Mnesia

    mnesia do
      table :return_previous_posts
    end

    actions do
      default_accept :*
      defaults [:read, :destroy, create: :*, update: :*]
    end

    attributes do
      uuid_primary_key :id, writable?: true
      attribute :title, :string, public?: true
      attribute :score, :integer, public?: true
      timestamps()
    end
  end

  setup do
    capture_log(fn -> Ash.DataLayer.Mnesia.start(Domain, [Post]) end)

    on_exit(fn ->
      capture_log(fn ->
        :mnesia.stop()
        :mnesia.delete_schema([node()])
      end)
    end)
  end

  test "the Mnesia data layer supports it" do
    assert Ash.DataLayer.data_layer_can?(Post, :return_previous)
  end

  test "upsert that inserts", do: upsert_insert(Post)
  test "upsert that updates", do: upsert_update(Post)
  test "upsert with the same values", do: upsert_same_values(Post)
  test "update", do: update(Post)
  test "update with the same values", do: update_same_values(Post)
  test "bulk update", do: bulk_update(Post)
  test "bulk upsert", do: bulk_upsert(Post)

  test "upsert that only touches updated_at on change",
    do: upsert_touches_updated_at_only_on_change(Post)

  test "previous_fields with a list", do: previous_fields_list(Post)
  test "previous_fields with all_except", do: previous_fields_all_except(Post)
  test "previous_fields on writes that change nothing", do: previous_fields_unchanged(Post)
  test "previous_fields: [] reports only what changed", do: changed_only(Post)
  test "select doesn't limit what is compared", do: changed_with_select(Post)
  test "previous_fields defaults to what the write returns", do: previous_fields_selected(Post)
  test "previous_fields on bulk writes", do: previous_fields_bulk(Post)
  test "previous_fields with an unknown attribute", do: previous_fields_unknown(Post)
  test "update_many", do: update_many(Post)
  test "returning on an update", do: returning_update(Post)
  test "returning on an upsert", do: returning_upsert(Post)
  test "returning on writes that change nothing", do: returning_unchanged(Post)
  test "returning on bulk writes", do: returning_bulk(Post)
  test "invalid returning expressions", do: returning_invalid(Post)
end
