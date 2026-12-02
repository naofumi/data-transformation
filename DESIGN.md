# Design: conversion core

How conversions are structured in this repo today.

A conversion is a pipeline of small steps: decode → validate input → look up masters → map fields → validate output → finalize cross-record rules → render. Mapping and domain rules belong to each job. Decode, lookup, issue/trace accounting, and orchestration belong to a shared shell under `lib/conversion/`. Jobs such as Zengin (`lib/zengin/`) and the demo under `examples/simple_converter/` sit on that shell. To add a job, start with `AGENTS.md` and the simple converter example.

## Layers

| Path | Role |
|---|---|
| `lib/conversion/` | Generic core: `Record`, `Rule`, `Issue`, `Trace`, `Schema`, `Reader` / `CsvReader`, `Lookup` / `MemoryLookup`, two-phase `Runner` |
| `lib/zengin/` | One product job: field map, domain rules/accumulators, zengin/journal renderers, job wiring |
| `examples/simple_converter/` | Minimal second job that depends only on `lib/conversion` |

Job code must not live inside `lib/conversion/`. The core never imports Zengin types.

## Pipeline

Each step has a clear owner:

| Step | Owner | Notes |
|---|---|---|
| Decode bytes → rows | `Reader` | Encoding scrub at the boundary; yields `[record, issues]` |
| Input / lookup / output checks | Job `Validator` + `Rule` | Declared `:replace` / `:skip` / `:abort` |
| Field mapping | Job `Converter` | Pure: record + lookup row → domain output |
| Cross-record checks | Validator `#observe_output` + `#finalize` | Narrow accumulators, not a full row list API |
| Wire bytes | Job `Renderer` | May materialize after finalization |
| Orchestration | `Conversion::Runner` | Two phases, then render |

Failures travel with the value they describe: an `Issue` references the `Rule`, reader, and row. There is no parallel “errors array” that callers must zip back to source lines. Downstream code acts on `Issue#behavior`.

## Core types

### Record

A format-agnostic row: `reader`, `line`, `fields`. Wire formats (CSV, fixed-width, JSON) all become `Record`s. Domain code reads fields; it does not parse encodings.

### Rule and Issue

A `Rule` is one named check with a failure behavior (`:replace`, `:skip`, `:abort`). An `Issue` is an immutable finding for that rule on a row (or file-level when row is nil). Behavior lives on the rule, not on a separate mode matrix.

### Schema

Declares how a Reader maps a wire row into `Record#fields` (encoding, optional column list, optional lookup `key`). `columns: []` means CSV headers become field keys.

### Reader protocol

Decode sits behind `Reader#each` / `#file_name`. The Runner never imports CSV or encodings. A second format is a new Reader, not a fork of the Runner. Encoding errors become `:replace` issues (〓) at this boundary; once a `Record` exists, fields are trusted UTF-8 strings.

`CsvReader` may still `File.binread` internally. That is an implementation detail. The contract is `each` yielding `[record, issues]` one row at a time. Swap the Reader to change I/O without touching jobs.

### Lookup protocol

Master and reference data go through `Lookup` (`#find`, `#select`) — not `Hash#[]` / `#fetch` / `#key?`. `MemoryLookup` is the in-process implementation; a SQLite- or API-backed lookup can implement the same two methods. Jobs depend on the narrow interface, not on the container that happens to hold the data today.

### Trace.with / Trace.record

Run accounting is block-scoped. `Trace.with { ... }` (the Runner already wraps `.call`) sets a thread-local; `Trace.record(name, ...)` updates it. Validators and filters do not take a `trace:` argument. Trace instances stay immutable; only the context pointer moves. Tests may inject a seed with `Trace.with(seeded)`.

### Two-phase Runner

Cross-record rules (e.g. uniqueness within a file) need knowledge that does not exist until every surviving row has been seen. The Runner therefore runs in two phases:

1. **Stream** — for each source row: decode issues → `validate_input` → optional hold filter → `validate_lookup` → `convert` → `validate_output` → `observe_output`.
2. **Finalize** — `validator.finalize` emits cross-record issues from job-owned accumulators; the Runner drops outputs implicated by `:skip`.

Then `#render`, then optional `validate_rendered`. Streaming is the default path; batch knowledge is explicit and bounded to finalization.

## Streaming contract

- Sources are Enumerables (`Reader#each`, `Lookup#select`).
- Converters and validators accept **one** record or output at a time, or run `#finalize` with **no** row list.
- They must not require `Array`.
- Cross-record state lives in **narrow accumulators** inside the validator (e.g. payee code → observed outputs). `observe_output` updates them; `finalize` reads them. The Runner never hands the validator an array of all rows.
- Materialization is allowed at the **writer** boundary (e.g. trailer totals), after finalization — not inside validation.

This is a guarantee about APIs, not a claim that every Reader is zero-copy. `CsvReader` may buffer; a future Reader need not.

## Job-specific layer

Anything that names the business stays in the job:

- Field mapping (`Converter` / `ZenginConversion`)
- Domain rules and accumulators (`Validator`)
- Output layouts (`Renderer`)
- Wiring: schemas, `LOOKUP_KEY`, duplicate-master rules, entry `.run`

Zengin is the reference product job. `examples/simple_converter/` is the minimal proof that another conversion can reuse `lib/conversion` unchanged. Naming, layout, and the duck types `Runner` expects are documented in `AGENTS.md`.

## Design principles (current)

| Principle | How it shows up |
|---|---|
| Foundational Thinking | Small core types (`Record`, `Rule`, `Issue`, `Trace`, `Schema`, `Reader`, `Lookup`, `Runner`) before more logic |
| Boundary Discipline | Decode and scrub at the Reader; Issues ride with values; conversion stays pure |
| Model the Domain | Failure on `Rule.behavior`, not a mode matrix |
| Subtract Before You Add | No ModePolicy, Verdict, or prop-drilled trace |
| Minimize Reader Load | `Trace.with`; jobs depend on Lookup/Reader contracts, not Hash/CSV details |
| Laziness Protocol | Smallest core that unlocks a second job; no speculative plugin bus |
