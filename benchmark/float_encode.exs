# Benchmark for reading floats: `Map.to_json/1` over 10,000 of them.
#
#   MIX_ENV=dev mix run benchmark/float_encode.exs

alias Yex.{Doc, Map}

setup = fn count ->
  doc = Doc.new()
  map = Doc.get_map(doc, "floats")
  Doc.transaction(doc, fn -> Enum.each(1..count, &Map.set(map, "k#{&1}", &1 + 0.1)) end)
  map
end

# Calls the NIF directly so the measurement is the conversion, not the dirty routing.
Benchee.run(
  %{"map_to_json" => fn map -> Yex.Nif.map_to_json(map, nil, nil) end},
  inputs: %{"10,000 floats" => 10_000},
  # Runs in the benchmarking process, which then owns the doc.
  before_scenario: setup,
  warmup: 2,
  time: 10
)
