# Simple converter (example job)

A second conversion that uses **only** `lib/conversion`. It does not load anything under `lib/zengin`. Copy this tree when scaffolding a new job; see root `AGENTS.md` for the full recipe.

## What it does

`orders.csv` + `customers.csv` → shipping-label CSV lines.

Rules:

| Rule | Behavior |
|---|---|
| Quantity positive | skip |
| Customer exists | skip |
| Order id unique per file | skip (finalize accumulator) |

## Per-file map (template)

| Path | Role |
|---|---|
| `lib/simple_converter.rb` | **Whole job in one file.** Defines `Schema`s, output `Label` type, `Converter` (field map), `Validator` (`Rule`s + `observe_output`/`finalize` accumulator), `Renderer`, and `SimpleConverter.run` which wires `CsvReader` → `load_lookup` → `Conversion::Runner`. |
| `run.rb` | Thin CLI: calls `.run` on the fixture paths and prints status, labels, and issues. Agents should keep an executable entry like this. |
| `fixtures/orders.csv` | Source stream (orders). Header names become `Record` field keys (`columns: []` on the schema). |
| `fixtures/customers.csv` | Master / lookup file. Schema `key: "customer_id"` drives `CsvReader#load_lookup` → `MemoryLookup`. |
| `README.md` | This file — what the job converts, how to run, expected outcome. |

Why this shape: everything an agent must implement for a new conversion (schema, rules, convert, validate, render, wire Runner) appears once, without Zengin noise. Larger jobs may split into `lib/<job>/{conversion,validator,renderers,runner}.rb` the way `lib/zengin/` does; the duck types stay the same.

## Run

From the repo root:

```bash
ruby examples/simple_converter/run.rb
```

Expected: labels for `O1` only. `O2` unknown customer, `O3` qty 0, both `O4` rows dropped as duplicates.
