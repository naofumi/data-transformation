# AGENTS.md — writing a new conversion

Recipe for adding a conversion job that reuses `lib/conversion` and follows the same style as `examples/simple_converter/` and `lib/zengin/`. Read this plus the example; open `DESIGN.md` only for *why*.

## 1. Where to put it

| Kind | Location | Pattern |
|---|---|---|
| Demo / learning job | `examples/<job_name>/` | Mirror `examples/simple_converter/` |
| First-class product job | `lib/<job_name>/` + thin `lib/<job_name>_converter.rb` entry | Mirror `lib/zengin/` + `lib/zengin_converter.rb` |

Minimum layout for an example:

```text
examples/<job_name>/
  README.md                 # what it converts + how to run
  run.rb                    # CLI that calls Job.run(...)
  lib/<job_name>.rb         # Schema, Rules, Converter, Validator, Renderer, .run
  fixtures/                 # small CSVs (or other wire files)
```

Do **not** put job types under `lib/conversion/`. That tree is the shared shell only.

## 2. What to reuse (`lib/conversion`)

Require once: `require_relative ".../lib/conversion"` (adjust depth).

| Piece | Use for |
|---|---|
| `Schema` | Encoding + optional lookup `key`; `columns: []` means header names become field keys |
| `CsvReader` / `Reader` | Decode → `[Record, issues]` per row; or implement `Reader#each` / `#file_name` for another format |
| `Lookup` / `MemoryLookup` | Masters via `#find` / `#select` — never `Hash#[]` in job code |
| `Record` | Input row (`reader`, `line`, `fields`); prefer `record.issue(rule, ...)` |
| `Rule` | Named check with `:replace` / `:skip` / `:abort` |
| `Issue` | Failure attached to a row (error-with-value; no parallel error list) |
| `Trace.with` / `Trace.record` | Runner already wraps `.call` in `Trace.with`; validators call `Trace.record(name, "evaluated", "passed"|"failed"|...)` |
| `Runner` | Two-phase orchestrator — you wire it; you do not reimplement the loop |

Streaming contract: converters/validators see **one** record or output at a time (plus `#finalize` with **no** row array). Do not require `Array` in those APIs.

## 3. What to implement (job-local)

Duck types expected by `Conversion::Runner`:

1. **Schemas** — one for the source stream, one for the master if you use lookup (`key:` = lookup column).
2. **Reader** — usually `Conversion::CsvReader.new(path:, schema:, duplicate_key_rule: optional)`. Build lookup with `reader.load_lookup` → `[Lookup, issues]`.
3. **Converter** — `#convert(record, matched_lookup_row)` → domain output. Optional `#on_hold?(record)` + `ON_HOLD_FILTER` constant for traced filters.
4. **Validator** — narrow methods only:
   - `validate_input(record)` → issues
   - `validate_lookup(record)` → issues (existence checks, etc.)
   - `validate_output(output)` → issues
   - `observe_output(output)` → update **job-owned** accumulators (e.g. id → outputs)
   - `finalize` → cross-record issues from those accumulators
   - `validate_rendered(rendered)` → file-level issues (or `[]`)
5. **Rules** — `Conversion::Rule` constants on the validator (or job module). One rule, one behavior.
6. **Renderer** — `#render(outputs_enumerable, params)` → string/bytes. Materialize here if needed, not inside validation.
7. **`.run(...)`** — construct readers, lookup, prepend abort/skip lookup issues into the source enumerable if needed, call `Conversion::Runner.new(...).call`, shape the result hash for callers.

Output objects should expose `#line` (and enough fields for Issues) so finalize `:skip` can drop by row.

## 4. Naming and directory conventions

- Module / entry: `SimpleConverter`, `ZenginConverter` — PascalCase job name.
- Classes inside the job: `Converter`, `Validator`, `Renderer` (or `*Conversion` when mapping is large).
- Constants: `LOOKUP_KEY`, `*_SCHEMA`, `Rule` constants in `SCREAMING_SNAKE`.
- Files: `lib/<job>/conversion.rb`, `validator.rb`, `renderers.rb`, `runner.rb` for multi-file jobs; one `lib/<job_name>.rb` is fine for small examples.
- Fixtures under `fixtures/`; keep them tiny and deterministic.
- Never depend on `lib/zengin` from another job — only `lib/conversion`.

## 5. Wire the Runner

```ruby
Conversion::Runner.new(
  source: source,          # Enumerable of [record_or_nil, issues]
  lookup: lookup,          # Conversion::Lookup
  converter: Converter.new,
  validator: Validator.new(lookup: lookup),
  renderer: Renderer.new,
  params: {},              # job params hash
  lookup_key: LOOKUP_KEY   # column on the source Record
).call
# => { "status" => "completed"|"aborted", "rendered" => ..., "issues" => [...], "trace" => {...} }
```

If `load_lookup` returns issues, yield `[nil, lookup_issues]` first (and stop the stream on `:abort`) before source rows — see `SimpleConverter.run` or `ZenginConverter::PrependIssues`.

## 6. Run and test

Example smoke:

```bash
ruby examples/<job_name>/run.rb
```

Repo suite (must stay green):

```bash
ruby spec/zengin_converter_test.rb
```

For a new job: add a small fixture-driven test (or assert on `run.rb` output) covering at least one happy row, one `:skip`, and one finalize/cross-record case if you have an accumulator.

## Checklist

- [ ] Files live under `examples/<job>/` or `lib/<job>/`, not in `lib/conversion/`
- [ ] Only `lib/conversion` reused; domain types are job-local
- [ ] Rules declare `:replace` / `:skip` / `:abort`; Issues ride with rows
- [ ] Cross-record state is a narrow accumulator + `#finalize`, not a full output array API
- [ ] Converter/validator APIs are single-record; renderer may materialize
- [ ] `Trace.record` used for evaluated/passed/failed (no `trace:` args)
- [ ] README + `run.rb` + fixtures so another agent can execute it
