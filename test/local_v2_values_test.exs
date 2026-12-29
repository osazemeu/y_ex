defmodule Yex.LocalV2ValuesTest do
  # v1 has JSON in an embed and a format, v2 any value: what JSON cannot hold has to stay in
  # every update that is written in v2
  use ExUnit.Case, async: true
  alias Yex.LocalDoc
  alias Yex.LocalDocEvents, as: Events
  alias Yex.Pure.{Update, UpdateV2}

  @text LocalDoc.text("t")
  @array LocalDoc.array("a")
  # (NaN and the infinities as they are read: lib0 writes them as floats)
  @odd (for bits <- [0x7FF8000000000000, 0x7FF0000000000000, 0xFFF0000000000000] do
          elem(Yex.Pure.Lib0.read_any(<<123, bits::64>>), 0)
        end) ++ [:undefined, %Yex.Buffer{data: <<0xFF, 1>>}]
  @value %{"list" => @odd, "map" => %{"in" => @odd}}
  @delta [
    %{insert: @value, attributes: Map.new(Enum.with_index(@odd), fn {v, i} -> {"f#{i}", v} end)}
  ]

  defp insert(doc) do
    [%{insert: embed, attributes: attributes}] = @delta
    LocalDoc.Text.insert_embed(doc, @text, 0, embed, attributes)
  end

  defp doc(opts \\ []), do: insert(LocalDoc.new([client_id: 7] ++ opts))

  defp read(update, doc \\ LocalDoc.new()) do
    {:ok, doc} = LocalDoc.apply_update(doc, update, :v2)
    doc
  end

  defp v2(doc) do
    {:ok, update} = LocalDoc.encode_state_as_update(doc, nil, :v2)
    update
  end

  # an update of client 9 whose first one is missing: it adds an embed and deletes an item
  defp late do
    first = LocalDoc.new(client_id: 9) |> LocalDoc.Array.push(@array, 1)
    next = first |> insert() |> LocalDoc.Array.delete(@array, 0, 1)

    {:ok, late} =
      LocalDoc.encode_state_as_update(next, LocalDoc.encode_state_vector(first, :v2), :v2)

    {first, late}
  end

  # (this one never went through v1)
  test "the state, with nothing waiting" do
    assert doc() |> v2() |> read() |> LocalDoc.Text.to_delta(@text) == @delta
  end

  test "the state, with structs and deletions that wait" do
    {first, late} = late()
    waiting = read(late, doc())
    assert LocalDoc.pending_update(waiting) != nil

    copy = waiting |> v2() |> read()
    assert LocalDoc.Text.to_delta(copy, @text) == @delta

    # what waited arrives whole too, and is taken in once the missing update is there
    copy = first |> v2() |> read(copy)
    assert LocalDoc.pending_update(copy) == nil
    assert LocalDoc.pending_delete_set(copy) == nil
    assert LocalDoc.Text.to_delta(copy, @text) == @delta ++ @delta
    assert LocalDoc.Array.to_list(copy, @array) == []
  end

  test "a part of the state, with something waiting" do
    {_first, late} = late()
    old = LocalDoc.new(client_id: 7) |> LocalDoc.Array.insert_list(@array, 0, [1, 2, 3])
    sv = LocalDoc.encode_state_vector(old, :v2)

    {:ok, update} =
      old |> insert() |> then(&read(late, &1)) |> LocalDoc.encode_state_as_update(sv, :v2)

    assert update |> read(old) |> LocalDoc.Text.to_delta(@text) == @delta
  end

  test "the update of a change" do
    {doc, _} = Events.monitor(LocalDoc.new(client_id: 7), :update_v2)
    {_, events} = doc |> insert() |> Events.take_events()
    assert [update] = for({_, <<_::binary>> = update, _} <- events, do: update)
    assert update |> read() |> LocalDoc.Text.to_delta(@text) == @delta
  end

  test "the state at a snapshot" do
    doc = doc(skip_gc: true)
    snapshot = LocalDoc.snapshot(doc)
    later = LocalDoc.Text.insert(doc, @text, 1, "later")
    {:ok, update} = LocalDoc.encode_state_from_snapshot(later, snapshot, :v2)
    assert update |> read() |> LocalDoc.Text.to_delta(@text) == @delta
  end

  # (Passed before v2 was written from the store too.) Where JSON loses nothing, v2 has to say what the update in v1 does.
  test "random documents, against their updates in v1" do
    for seed <- 1..60 do
      :rand.seed(:exsss, {seed, 1, 1})
      skip_gc = rem(seed, 2) == 0
      peer = Enum.reduce(1..15, LocalDoc.new(client_id: 9), fn _, d -> change(d) end)
      # (one change of the peer is left out: the next one waits for it)
      late = LocalDoc.encode_state_vector(LocalDoc.Array.push(peer, @array, 0), :v1)
      last = peer |> LocalDoc.Array.push(@array, 0) |> change() |> LocalDoc.Array.push(@array, 1)
      {:ok, late} = LocalDoc.encode_state_as_update(last, late)
      {:ok, base} = LocalDoc.encode_state_as_update(peer)

      doc = LocalDoc.new(client_id: 7, skip_gc: skip_gc)
      {doc, _} = Events.monitor(doc, :update_v1, :v1)
      {doc, _} = Events.monitor(doc, :update_v2, :v2)
      {:ok, doc} = LocalDoc.apply_update(doc, base)
      doc = Enum.reduce(1..15, doc, fn _, d -> change(d) end)
      snapshot = LocalDoc.snapshot(doc)
      {sv1, sv2} = {LocalDoc.encode_state_vector(doc), LocalDoc.encode_state_vector(doc, :v2)}
      doc = Enum.reduce(1..5, doc, fn _, d -> change(d) end)
      {:ok, doc} = LocalDoc.apply_update(doc, late)
      assert LocalDoc.pending_update(doc) != nil

      for {sv1, sv2} <- [{nil, nil}, {sv1, sv2}] do
        {:ok, v1} = LocalDoc.encode_state_as_update(doc, sv1)
        assert LocalDoc.encode_state_as_update(doc, sv2, :v2) == LocalDoc.Update.to_v2(v1)
      end

      {doc, events} = Events.take_events(doc)
      v1s = for {:v1, update, _} <- events, do: update
      v2s = for {:v2, update, _} <- events, do: update
      assert length(v1s) > 15
      assert length(v1s) == length(v2s)
      for {v1, v2} <- Enum.zip(v1s, v2s), do: same(v1, v2)

      if skip_gc do
        {:ok, v1} = LocalDoc.encode_state_from_snapshot(doc, snapshot)
        {:ok, v2} = LocalDoc.encode_state_from_snapshot(doc, snapshot, :v2)
        same(v1, v2)
      end
    end
  end

  # What waits is of another client, so the structs of this one have to be those that the
  # document sends when nothing waits, which is written by other code.
  test "a part from any clock, with something waiting" do
    {_first, late} = late()

    for seed <- 1..60 do
      :rand.seed(:exsss, {seed, 2, 2})
      doc = LocalDoc.new(client_id: 7) |> LocalDoc.Text.insert(@text, 0, "a\u{1F600}b\u{1F600}c")
      doc = Enum.reduce(1..10, doc, fn _, d -> change(d) end)
      waiting = read(late, doc)

      for clock <- 0..doc.store.sv[7], sv = %{7 => clock} do
        {plain, _, _} = Update.decode(Update.encode_state_as_update(doc.store, sv))
        {v1, _, _} = Update.decode(Update.encode_state_as_update(waiting.store, sv))
        {v2, _, _} = UpdateV2.decode(UpdateV2.encode_state_as_update(waiting.store, sv))
        assert {clock, v1[7]} == {clock, plain[7]}
        assert {clock, v2[7]} == {clock, plain[7]}
        assert [_ | _] = v2[9]
      end
    end
  end

  # (the flag of a key next to an origin is lost when an update is decoded: no bytes are compared)
  defp same(v1, v2), do: assert(LocalDoc.Update.to_v1(v2) == {:ok, v1_of(v1)})

  defp v1_of(v1) do
    {:ok, v2} = LocalDoc.Update.to_v2(v1)
    {:ok, v1} = LocalDoc.Update.to_v1(v2)
    v1
  end

  defp change(doc) do
    length = LocalDoc.Text.length(doc, @text)
    at = :rand.uniform(length + 1) - 1

    case :rand.uniform(6) do
      1 -> LocalDoc.Text.insert(doc, @text, at, Enum.random(["ab", "h\u00e9", "\u{1F600}x"]))
      2 -> LocalDoc.Text.insert_embed(doc, @text, at, %{"e" => "x"}, %{"b" => true})
      3 when length > at -> LocalDoc.Text.delete(doc, @text, at, 1)
      4 -> LocalDoc.Map.set(doc, LocalDoc.map("m"), Enum.random(["a", "b"]), at)
      5 -> LocalDoc.Array.push(doc, @array, Yex.MapPrelim.from(%{"n" => at}))
      _ -> LocalDoc.Array.push(doc, @array, at)
    end
  end
end
