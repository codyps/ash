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

    assert {true, changed, nil} = meta(post)
    assert :title in changed
    assert :score in changed
    refute :updated_at in changed
  end

  def upsert_update(resource) do
    post = create!(resource, %{title: "a", score: 1})
    tick()

    updated = upsert!(resource, %{id: post.id, title: "a", score: 2})

    assert {true, [:score], previous} = meta(updated)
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
    assert {false, [], %{score: 1}} = meta(updated)
  end

  def update(resource) do
    post = create!(resource, %{title: "a", score: 1})

    updated =
      post
      |> Ash.Changeset.for_update(:update, %{title: "b"})
      |> Ash.update!(return_previous?: true)

    assert {true, [:title], %{title: "a", score: 1}} = meta(updated)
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

    assert {true, [:score], %{score: 1}} = meta(by_id[post.id])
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

    assert {true, [:title], %{title: "a"}} = meta(by_id[existing.id])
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
    assert {true, [:score], %{score: 1}} = meta(changed)
  end
end

defmodule Ash.Test.Actions.ReturnPreviousTest do
  @moduledoc false
  use ExUnit.Case, async: true

  import Ash.Test.Actions.ReturnPrevious.Cases
  alias Ash.Test.Domain, as: Domain
  require Ash.Expr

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

  test "an atomic update reports the value it replaced" do
    post = create!(Post, %{title: "a", score: 1})

    updated =
      post
      |> Ash.Changeset.new()
      |> Ash.Changeset.atomic_update(:score, Ash.Expr.expr(score + 10))
      |> Ash.Changeset.for_update(:update_atomically, %{})
      |> Ash.update!(return_previous?: true)

    assert updated.score == 11
    assert {true, [:score], %{score: 1}} = meta(updated)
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

    assert {true, [:score], %{score: 1}} = meta(by_id[post.id])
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

  describe "unsupported resources" do
    alias Ash.Test.Temporal.EtsVersioned

    test "the ETS data layer supports it, except for temporal resources" do
      assert Ash.DataLayer.data_layer_can?(Post, :return_previous)
      refute Ash.DataLayer.data_layer_can?(EtsVersioned, :return_previous)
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
end
