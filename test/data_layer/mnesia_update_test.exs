# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Test.DataLayer.MnesiaUpdateTest do
  @moduledoc false
  # Mnesia is global, so these don't run concurrently.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  require Ash.Expr
  alias Ash.Test.Domain, as: Domain

  defmodule Post do
    @moduledoc false
    use Ash.Resource, domain: Domain, data_layer: Ash.DataLayer.Mnesia

    mnesia do
      table :mnesia_update_posts
    end

    actions do
      default_accept :*
      defaults [:read, :destroy, create: :*, update: :*]

      update :bump do
        change atomic_update(:score, Ash.Expr.expr(score + 1))
      end

      create :upsert_title do
        accept [:id, :title, :score]
        upsert? true
        upsert_identity :unique_title
        upsert_fields []
        # Without the action's own transaction, the upsert is all that keeps this consistent.
        transaction? false
        change atomic_update(:score, Ash.Expr.expr(score + 1))
      end
    end

    identities do
      identity :unique_title, [:title], pre_check_with: Ash.Test.Domain
    end

    attributes do
      uuid_primary_key :id, writable?: true
      attribute :title, :string, public?: true
      attribute :score, :integer, public?: true
      timestamps()
    end
  end

  defmodule Page do
    @moduledoc false
    use Ash.Resource, domain: Domain, data_layer: Ash.DataLayer.Mnesia

    mnesia do
      table :mnesia_update_pages
    end

    actions do
      default_accept :*
      defaults [:read, create: :*]

      create :upsert_slug do
        upsert? true
        upsert_identity :unique_live_slug
        upsert_fields [:score]
      end
    end

    identities do
      identity :unique_live_slug, [:slug],
        pre_check_with: Ash.Test.Domain,
        nils_distinct?: false,
        where: Ash.Expr.expr(live == true)
    end

    attributes do
      uuid_primary_key :id, writable?: true
      attribute :slug, :string, public?: true
      attribute :live, :boolean, public?: true, default: false
      attribute :score, :integer, public?: true
    end
  end

  setup do
    capture_log(fn -> Ash.DataLayer.Mnesia.start(Domain, [Post, Page]) end)

    on_exit(fn ->
      capture_log(fn ->
        :mnesia.stop()
        :mnesia.delete_schema([node()])
      end)
    end)
  end

  defp create!(attrs) do
    Post
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!()
  end

  defp stored(post), do: Ash.get!(Post, post.id)

  test "an update writes only what it changes, even from a stale record" do
    stale = create!(%{title: "a", score: 1})
    stale |> stored() |> Ash.Changeset.for_update(:update, %{score: 10}) |> Ash.update!()

    updated =
      stale
      |> Ash.Changeset.for_update(:update, %{title: "b"})
      |> Ash.update!(return_previous?: true)

    assert %{title: "b", score: 10} = stored(stale)
    assert updated.score == 10
    assert Ash.Resource.get_metadata(updated, :changed_attributes) == [:title, :updated_at]
    assert Ash.Resource.get_metadata(updated, :previous_record).score == 10
  end

  test "atomic updates are applied to the stored record" do
    stale = create!(%{title: "a", score: 1})
    stale |> stored() |> Ash.Changeset.for_update(:update, %{score: 10}) |> Ash.update!()

    updated =
      stale
      |> Ash.Changeset.for_update(:bump, %{})
      |> Ash.update!(
        return_previous?: true,
        returning: [d: Ash.Expr.expr(score - previous(score))]
      )

    assert updated.score == 11
    assert stored(stale).score == 11
    assert Ash.Resource.get_metadata(updated, :returning) == %{d: 1}
    assert Ash.Resource.get_metadata(updated, :previous_record).score == 10
  end

  test "concurrent atomic updates don't lose increments" do
    post = create!(%{title: "a", score: 0})

    1..20
    |> Task.async_stream(
      fn _ -> post |> Ash.Changeset.for_update(:bump, %{}) |> Ash.update!() end,
      max_concurrency: 20
    )
    |> Stream.run()

    assert stored(post).score == 20
  end

  test "a record loaded with select can be updated" do
    post = create!(%{title: "a", score: 1})

    selected =
      Post
      |> Ash.Query.select([:id])
      |> Ash.read_one!()

    updated =
      selected
      |> Ash.Changeset.for_update(:update, %{title: "b"})
      |> Ash.update!(return_previous?: true)

    assert %{title: "b", score: 1} = stored(post)
    assert :title in Ash.Resource.get_metadata(updated, :changed_attributes)
    refute :score in Ash.Resource.get_metadata(updated, :changed_attributes)
  end

  test "a bulk update writes only what it changes" do
    stale = create!(%{title: "a", score: 1})
    stale |> stored() |> Ash.Changeset.for_update(:update, %{score: 10}) |> Ash.update!()

    %Ash.BulkResult{status: :success} =
      Ash.update_many!([{stale, %{title: "m"}}], Post, :update,
        strategy: [:atomic_batches, :stream]
      )

    assert %{title: "m", score: 10} = stored(stale)
  end

  test "concurrent upserts on an identity see each other's writes" do
    results =
      1..20
      |> Task.async_stream(
        fn _ ->
          Post
          |> Ash.Changeset.for_create(:upsert_title, %{
            id: Ash.UUID.generate(),
            title: "same",
            score: 0
          })
          |> Ash.create(return_previous?: true)
        end,
        max_concurrency: 20
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.all?(results, &match?({:ok, _}, &1))

    inserted =
      Enum.count(results, fn {:ok, record} ->
        is_nil(Ash.Resource.get_metadata(record, :previous_record))
      end)

    assert inserted == 1
    assert [%{score: 19}] = Ash.read!(Post)
  end

  describe "a bulk create batch that fails part-way" do
    setup do
      taken = create!(%{title: "taken", score: 0})
      # The last input reuses an id that's already stored, which fails in the data layer.
      inputs = [
        %{id: Ash.UUID.generate(), title: "a", score: 0},
        %{id: Ash.UUID.generate(), title: "b", score: 0},
        %{id: taken.id, title: "c", score: 0}
      ]

      %{inputs: inputs}
    end

    test "writes none of the batch", %{inputs: inputs} do
      assert %Ash.BulkResult{status: :error} =
               Ash.bulk_create(inputs, Post, :create, transaction: false, return_errors?: true)

      assert [%{title: "taken"}] = Ash.read!(Post)
    end

    test "writes none of the batch when upserting", %{inputs: inputs} do
      assert %Ash.BulkResult{status: :error} =
               Ash.bulk_create(inputs, Post, :upsert_title,
                 transaction: false,
                 return_errors?: true
               )

      assert [%{title: "taken"}] = Ash.read!(Post)
    end
  end

  describe "upserts use the identity" do
    defp upsert(resource, action, inputs, :single) do
      for input <- inputs do
        resource
        |> Ash.Changeset.for_create(action, Map.put(input, :id, Ash.UUID.generate()))
        |> Ash.create!()
      end
    end

    defp upsert(resource, action, inputs, :bulk) do
      inputs = Enum.map(inputs, &Map.put(&1, :id, Ash.UUID.generate()))

      assert %Ash.BulkResult{status: :success} =
               Ash.bulk_create(inputs, resource, action, return_errors?: true)
    end

    defp create_page!(attrs), do: Ash.create!(Page, attrs)

    for mode <- [:single, :bulk] do
      test "#{mode}: nil values are distinct by default" do
        create!(%{title: nil, score: 0})
        upsert(Post, :upsert_title, [%{title: nil, score: 0}], unquote(mode))

        assert [%{score: 0}, %{score: 0}] = Ash.read!(Post)
      end

      test "#{mode}: nil values conflict when nils_distinct? is false" do
        create_page!(%{slug: nil, live: true, score: 0})
        upsert(Page, :upsert_slug, [%{slug: nil, live: true, score: 5}], unquote(mode))

        assert [%{slug: nil, score: 5}] = Ash.read!(Page)
      end

      test "#{mode}: only records matching the identity's where conflict" do
        create_page!(%{slug: "a", score: 0})
        live = create_page!(%{slug: "b", live: true, score: 0})

        upsert(
          Page,
          :upsert_slug,
          [%{slug: "a", live: true, score: 5}, %{slug: "b", live: true, score: 5}],
          unquote(mode)
        )

        pages = Ash.read!(Page)
        assert length(pages) == 3
        assert %{score: 0} = Enum.find(pages, &(&1.slug == "a" and not &1.live))
        assert %{score: 5} = Enum.find(pages, &(&1.slug == "a" and &1.live))
        assert %{score: 5} = Ash.get!(Page, live.id)
      end
    end
  end

  test "an update can change the primary key" do
    post = create!(%{title: "a", score: 1})
    new_id = Ash.UUID.generate()

    updated =
      post
      |> Ash.Changeset.for_update(:update, %{id: new_id, title: "b"})
      |> Ash.update!()

    assert updated.id == new_id
    assert %{title: "b", score: 1} = Ash.get!(Post, new_id)
    assert {:error, _} = Ash.get(Post, post.id)
  end
end
