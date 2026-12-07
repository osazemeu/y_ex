# Benchmark for Yex.Nif.dirty_delta_length/0.
# The text delta readers cost what the text holds, so this compares Yex.Text and Yex.XmlText
# delta reads on normal vs DirtyCpu schedulers across text lengths, then measures what the
# length check adds to a small call.
# The worst shape per unit of length is a text whose every unit is a Yex.Map embed: each one
# is its own delta op and its own shared-type handle. A run of plain characters is one op
# whatever its length, shown for contrast.
# Limit: largest power of two below the smallest length whose normal median exceeds 1 ms.
# Run with: MIX_ENV=dev mix run benchmark/dirty_text_delta.exs

alias Yex.{Doc, Text, XmlText, XmlFragment, XmlTextPrelim, MapPrelim}

map_embeds = fn n ->
  doc = Doc.new()
  text = Doc.get_text(doc, "t")
  xml_text = XmlFragment.push_and_get(Doc.get_xml_fragment(doc, "x"), XmlTextPrelim.from(""))

  Doc.transaction(doc, fn ->
    for i <- 0..(n - 1) do
      Text.insert_embed(text, i, MapPrelim.from(%{"type" => "p"}))
      XmlText.insert_embed(xml_text, i, MapPrelim.from(%{"type" => "p"}))
    end
  end)

  %{text: text, xml_text: xml_text}
end

# Alternating formatting splits the characters into one op per character.
formatted_chars = fn n ->
  doc = Doc.new()
  text = Doc.get_text(doc, "t")
  xml_text = XmlFragment.push_and_get(Doc.get_xml_fragment(doc, "x"), XmlTextPrelim.from(""))
  Text.insert(text, 0, String.duplicate("x", n))
  XmlText.insert(xml_text, 0, String.duplicate("x", n))

  Doc.transaction(doc, fn ->
    for i <- 0..(n - 1)//2 do
      Text.format(text, i, 1, %{"bold" => true})
      XmlText.format(xml_text, i, 1, %{"bold" => true})
    end
  end)

  %{text: text, xml_text: xml_text}
end

plain_chars = fn n ->
  doc = Doc.new()
  text = Doc.get_text(doc, "t")
  xml_text = XmlFragment.push_and_get(Doc.get_xml_fragment(doc, "x"), XmlTextPrelim.from(""))
  Text.insert(text, 0, String.duplicate("x", n))
  XmlText.insert(xml_text, 0, String.duplicate("x", n))
  %{text: text, xml_text: xml_text}
end

inputs =
  for(
    n <- [16, 128, 256, 512, 750, 1_000, 1_024, 1_500, 2_000, 5_000, 20_000],
    do: {"#{n} map embeds", map_embeds.(n)}
  ) ++
    for(n <- [1_000, 5_000, 20_000], do: {"#{n} formatted chars", formatted_chars.(n)}) ++
    for n <- [20_000, 1_000_000], do: {"#{n} plain chars", plain_chars.(n)}

bench = fn jobs, inputs ->
  Benchee.run(jobs,
    inputs: inputs,
    # Free each call's result outside the timed call.
    after_each: fn _ ->
      :erlang.garbage_collect()
      :erlang.yield()
    end,
    warmup: 1,
    time: 2
  )
end

# `limit` nil: never decline, so the normal NIF always does the work.
IO.puts("\n=== text_to_delta: normal vs DirtyCpu scheduler (NIF direct) ===\n")

bench.(
  %{
    "normal" => fn %{text: t} -> Yex.Nif.text_to_delta(t, nil, nil) end,
    "dirty" => fn %{text: t} -> Yex.Nif.text_to_delta_dirty(t, nil) end
  },
  inputs
)

IO.puts("\n=== xml_text_to_delta: normal vs DirtyCpu scheduler (NIF direct) ===\n")

bench.(
  %{
    "normal" => fn %{xml_text: t} -> Yex.Nif.xml_text_to_delta(t, nil, nil) end,
    "dirty" => fn %{xml_text: t} -> Yex.Nif.xml_text_to_delta_dirty(t, nil) end
  },
  inputs
)

IO.puts("\n=== cost of the length check on small texts ===\n")

bench.(
  %{
    "text_to_delta, no limit" => fn %{text: t} -> Yex.Nif.text_to_delta(t, nil, nil) end,
    "text_to_delta, limit checked" => fn %{text: t} ->
      Yex.Nif.text_to_delta(t, nil, Yex.Nif.dirty_delta_length())
    end
  },
  Enum.take(inputs, 2)
)
