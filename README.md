# data-transformation

A Ruby converter for Japanese back-office files. It turns `支払予定` (payments, Windows-31J CSV) and `取引先口座マスタ` (account master, UTF-8 CSV) into a `総合振込` file (120-byte Shift_JIS zengin records) and a `仕訳` journal CSV (Windows-31J).

The conversion spec is in `docs/zengin-spec.md`. The platform requirements and research are in `docs/design-notes.md`.

Ruby 3.2, standard library only.

```bash
ruby spec/zengin_converter_test.rb
```

## Usage

```ruby
require_relative "lib/zengin_converter"

result = ZenginConverter.run(
  payments_path: "payments.csv",
  accounts_path: "accounts.csv",
  params: {
    "client_code" => "1234567890",
    "client_name" => "ｻﾝﾌﾟﾙｼﾖｳｼﾞ(ｶ",
    "transfer_date" => "2026-11-25",
    "bank_code" => "0005",
    "branch_code" => "001",
    "account_type" => "1",
    "account_number" => "7777777"
  }
)

result["status"]  # "completed" or "aborted"
result["zengin"]  # Shift_JIS bytes, or nil when aborted
result["journal"] # Windows-31J bytes, or nil when aborted
result["issues"]  # every issue found, in order
result["trace"]   # per rule: evaluated / matched / passed / failed counts
```

## Structure

The converter does five things: decode the input, validate it, map each payment field by field, validate the output, and render it. Two job classes hold the zengin-specific parts. Two framework pieces hold everything else.

| File | Layer | Responsibility |
|---|---|---|
| `lib/boundary_codecs.rb` | Framework | `InputReader` decodes CSV bytes into `Payment` and `Account` values. Bytes that cannot be decoded become 〓 and are reported. `OutputRenderer` writes the zengin records and the journal CSV. |
| `lib/runner.rb` | Framework | `Runner` is the single execution path. It applies each rule's declared behavior. |
| `lib/zengin_conversion.rb` | Job | `ZenginConversion` maps `(Payment, Account, params)` to a `Transfer`, one method per output field. It does no I/O and no validation. |
| `lib/zengin_validator.rb` | Job | `ZenginValidator` holds every rule, each with its declared behavior. |
| `lib/records.rb` | Values | Immutable `Data` types: `Rule`, `Issue`, `Payment`, `Account`, `Transfer`, plus `Trace`. |
| `lib/zengin_converter.rb` | Entry | `ZenginConverter.run(payments_path:, accounts_path:, params:)`. |

`Payment`, `Account` and `Transfer` hold a reference to the `InputReader` that produced them. An `Issue` gets its file name through that reference.

Trace counts flow through a block-scoped context: `Trace.with { ... }` sets a thread-local (pass an explicit Trace only in tests), and `Trace.record(...)` updates it. Validators and filters do not take a trace argument.

## Rule behaviors

Each rule declares what happens when it fails:

| Behavior | Used for | Effect |
|---|---|---|
| `:replace` | Encoding errors | The value is replaced with 〓 (Windows-31J `0x81AC`), the issue is reported, and the row continues. |
| `:skip` | Validation errors | The row produces no output. Every rule is still evaluated, so one run reports every error to fix. |
| `:abort` | Any other error | The run stops and writes nothing. |

| Rule | Spec id | Behavior |
|---|---|---|
| Input text valid in source encoding | R2 / R3 | replace |
| CSV header row present | | abort |
| CSV syntax well-formed | | abort |
| Account master Torikisaki code unique | load | abort |
| Torikisaki code required | IN-1 | skip |
| Payment amount whole yen format | IN-2 | skip |
| Memo not empty | IN-3 | skip |
| On-hold payment not transferred | CV-1 | filter (traced, no issue) |
| Payee account exists in account master | CV-2 | skip |
| Payee kana Zengin characters and 30 byte limit | OUT-1 | skip |
| Transfer amount 1 to 9,999,999,999 yen | OUT-2 | skip |
| One transfer per Torikisaki code per file | OUT-3 | skip |
| Journal text writable in Windows-31J | OUT-4 | replace |
| Zengin trailer count and total match data records | FILE-1 | abort |
| Conversion runtime error | | abort |
