# Design: a reusable conversion core

Lessons from turning one Zengin converter into a thin platform that other jobs can sit on.

The method was pstack’s **Redesign from First Principles**: treat “many conversions, several wire formats, declared failure behaviors, one run report” as if it had been the day-one assumption, then extract only what that design needs. The Zengin job is an *extension* of that core, not the other way around.

That extraction did not start from a blank file. It started from a redesign of *one* converter (2026-12-01), which established the domain shapes and discipline the core later generalized. The sections below first record those lessons, then the modularization that followed (2026-12-02).

## Foundation: first-principles redesign of the converter

Before there was a reusable shell, there was a single Zengin job that had grown into one place that read a file and emitted everything. The redesign asked what conversion *is*, not how to patch that function.

### Pipeline of small pure steps

A conversion is a sequence of steps with clear inputs and outputs: decode a line → validate eligibility → map fields → validate the result → render. Each step is small and, where possible, pure: given a record (and any declared lookups), return a value or an issue. Orchestration gathers those results; it does not hide domain work inside I/O.

The lesson: one big “read file, do everything” function conflates boundaries. Splitting the pipeline makes each decision testable and replaceable without rewriting the run.

### Core domain elements, each its own class

The redesign named the pieces that kept reappearing and gave each a home:

| Element | Role |
|---|---|
| Converter | Field mapping from input record to domain output |
| Input reader | Bytes → rows (decode at the boundary) |
| Renderer | Domain outputs → wire bytes |
| Record | One logical row with provenance (`line`, fields) |
| Validation | Rules that accept or reject, with declared failure behavior |

Mapping each to its own class was not ceremony. It forced the question “who owns this decision?” and stopped validation logic from living inside the reader or the renderer.

### Boundary discipline: error-versus-value separation

A bad line is still a line. The early habit of a happy path plus a second list of failures made every caller reconcile two streams. The redesign attached the problem to the record: an `Issue` rides with the row (or with a nil output when conversion cannot proceed). There is no parallel “errors array” that the orchestrator must zip back to source lines.

The lesson (Boundary Discipline): keep the failure *with* the value it describes. Downstream filters decide skip / abort / continue from the issue’s behavior; they do not reconstruct provenance from a side channel.

### Direct concepts over layered leftovers

The previous structure had grown intermediaries that named *how the old code was organized*, not *what the domain is*: `AccountMaster`, `PaymentsFile`, `Line`, `process_rows`, line-number lookup tables. Those layers forced readers to learn the scaffolding before the business.

The redesign deleted them in favor of the concepts above. Masters became data the validator looks up; files became what a reader yields; line numbers became a field on `Record` / `Issue`. Less indirection, same behavior.

### Exhaust the design space

The first structure that “worked” was not the target. Candidates were written and compared (pipeline shape, where issues live, how uniqueness is observed) until one design earned the job of becoming *the* converter. Settling early would have frozen accidental layering; exhausting the space made the later extraction possible, because the surviving shapes were already close to reusable.

### What this foundation unlocked

`Record`, `Rule`, `Issue`, `Trace`, `Schema`, `Reader`, `Lookup`, and the two-phase `Runner` are not a second redesign. They are the Dec 1 domain, lifted out of the Zengin job so a second conversion can reuse the same shell. The sections that follow explain *why* each of those core pieces looks the way it does.

## What the core is for

A conversion job does five things: decode input, validate eligibility, map fields, validate output, render. Two of those belong to the job (mapping and domain rules). The rest belong to a shared shell: how bytes become rows, how masters are looked up, how issues and traces accumulate, how a run is orchestrated.

`lib/conversion/` is that shell. `lib/zengin/` is one job.

## Why a Reader protocol

Wire formats are not domain types. CSV, fixed-width bank files, and JSON arrays all become the same thing inside the system: a `Record` with `reader`, `line`, and `fields`.

Putting decode behind `Reader#each` means:

- The Runner never imports CSV or encodings.
- A second format is a new Reader, not a fork of the Runner.
- Encoding scrubbing (`〓` + `:replace` issues) stays at the boundary (Boundary Discipline): once a `Record` exists, fields are trusted UTF-8 strings.

`CsvReader` may still `File.binread` today. That is an implementation detail of one Reader. The **contract** is `each` yielding `[record, issues]`. Swap the Reader to get true line-at-a-time I/O without touching jobs.

## Why Lookup replaces Hash

The first design passed a frozen `Hash` of accounts into the validator and called `Hash#[]` / `#fetch` / `#key?`. That baked “master data is an in-memory hash” into every call site.

`Lookup` exposes only `#find` and `#select`. `MemoryLookup` is the in-process implementation. A SQLite- or API-backed lookup can implement the same two methods later. Jobs never assume Hash.

The lesson: the shape of a dependency should be the smallest interface the domain needs, not the container you happened to fill first (Foundational Thinking + Type System Discipline).

## Why the Runner is two-phase

Cross-record rules (e.g. “at most one transfer per payee per file”) need knowledge that does not exist until every surviving row has been seen. If the Runner only streams, you cannot answer them. If it only batches, you force every job to materialize everything up front.

Two phases:

1. **Stream** — for each source row: decode issues → input rules → convert → output rules → `observe_output`.
2. **Finalize** — `validator.finalize` emits cross-record issues from whatever the validator accumulated; the Runner drops outputs implicated by `:skip`.

Then render. File-level checks (`validate_rendered`) run on what was written.

Streaming is the default path; batch knowledge is explicit and bounded to finalization.

## Why validators own narrow accumulators

The early design collected every `Transfer` into an array and passed that array into `validate_batch`, which `group_by`’d the whole list. That made “list of all outputs” the API for uniqueness, even though uniqueness only needs payee codes (and enough provenance to build an `Issue`).

Now the validator’s `observe_output` updates a small structure (e.g. payee code → observed outputs). `#finalize` reads that structure and returns issues. The Runner never hands the validator an `Array` of rows.

Narrow accumulators keep cross-record state *inside* the rule owner, match the streaming contract, and leave the door open to spill-to-disk accumulators without changing the Runner.

## Why Trace.with is block-scoped

Trace counts used to be threaded through every `validate_*` signature and reassigned at every call site (`trace = verdict.trace`). That was prop-drilling: the same value passed for bookkeeping, not for domain meaning (Minimize Reader Load).

`Trace.with { ... }` sets a thread-local for the run. `Trace.record(...)` updates the pointer. Validators and filters do not take a `trace:` argument. Tests can still inject a seed with `Trace.with(seeded)`.

Trace instances stay immutable; only the context pointer moves. That preserves the pure-value habit without the signature noise.

## The streaming contract (enumerables, not arrays)

Rules for the core and for jobs:

- Sources are Enumerables (`Reader#each`, `Lookup#select`).
- Converters and validators accept **one** record or output at a time, or run `#finalize` with **no** row list.
- They must not require `Array`.
- Materialization is allowed at the **writer** boundary (e.g. trailer totals), after finalization — not inside validation.

This is a guarantee about APIs, not a claim that every Reader is zero-copy today. The Zengin `CsvReader` buffers; a future Reader need not.

## What stays job-specific

Anything that names the business: field mapping (`ZenginConversion`), domain rules and accumulators (`ZenginValidator`), output byte layouts (`OutputRenderer`), and job wiring (schemas, lookup key, duplicate-master rule).

A second job should bring those pieces and reuse `lib/conversion` unchanged. See `examples/simple_converter/` for a minimal proof.

## Principles that shaped this

| Principle | Decision |
|---|---|
| Redesign from First Principles | Multi-job conversion as the foundation; Zengin as an extension |
| Foundational Thinking | `Record`, `Rule`, `Issue`, `Trace`, `Schema`, `Reader`, `Lookup` before more logic |
| Boundary Discipline | Decode and scrub at the Reader; conversion stays pure |
| Model the Domain | Failure on `Rule.behavior`, not a mode matrix |
| Subtract Before You Add | No ModePolicy, Verdict, or prop-drilled trace |
| Minimize Reader Load | `Trace.with`; no one-caller compatibility aliases |
| Laziness Protocol | Smallest core that unlocks a second job; no speculative plugin bus |
