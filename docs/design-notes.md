# Data Transform Service: design notes

Status: research and requirements behind the converter in `lib/` (see the README for its structure). Figures marked "estimate" are estimates; everything else is sourced (list at the end) or was measured on the box with Ruby 3.x.

## 1. Context and firm requirements

The service converts business files and API data between formats for Japanese enterprise back-office work (accounting, banking, HR, ERP feeds). It replaces work that would otherwise be done in Workato or a Japanese EAI tool (ASTERIA Warp, DataSpider Servista). It is enterprise-grade, not "lightweight": an engagement of this kind can cost tens of millions of yen, and the platform has to justify that.

Firm (stated by Naofumi):

- Ruby is the implementation language. Rails is available where a UI or persistence needs it.
- Code-first with inversion of control: an engineer writes a Ruby class for each conversion; the framework instantiates it, feeds it input and collects what it produces.
- Scale: tens of thousands of conversions per night or more, with headroom.
- Each validation rule declares its own failure behavior (replace, skip or abort; section 4), covering both input and output validation.
- Converter code must be easy to read side by side with the written requirements it implements, and traceable to them.
- Shift_JIS / Windows-31J handling is first-class: substitutions are explicit and recorded, never silent.

## 2. Requirements list

Must / should / could. Wording is neutral on purpose: these say what the platform must do, not how the API looks.

| Id | Priority | Requirement | Why / evidence |
|---|---|---|---|
| R1 | must | Per-file dialect: encoding (UTF-8, UTF-8 with BOM, Shift_JIS, Windows-31J), delimiter, quoting, newline, header row, preamble lines | Japanese bank and accounting exports vary |
| R2 | must | Unmappable characters on encode: substitute a configured character and record every failure (run, row, column, codepoint); optional explicit character map (e.g. U+301C → U+FF5E); fail the run above a threshold | Section 5 |
| R3 | must | Decode errors: invalid byte sequences are replaced with 〓 and reported with line number and bytes, never a silent U+FFFD | Section 5 |
| R4 | must | Conversions are written as Ruby classes that the framework runs. Conditions, lookups, switching record type per row, one source row to many output records, aggregation and multi-record-type files are all expressible in plain Ruby | Owner requirement; section 6 |
| R5 | must | Typed field parsing: 和暦 and Western dates, yen amounts with commas, full-width / half-width normalisation | Common in Japanese sources |
| R6 | must | Per-run record of failed rows with row, reason and source reference | Audit |
| R7 | must | Idempotency: stable record keys plus a ledger of keys already written; idempotency keys on API writes | Reruns must not duplicate |
| R8 | must | Dry run that produces the planned writes and a diff, with no side effects | Several target systems cannot undo an import |
| R9 | must | Throughput: tens of thousands of conversions per night with headroom; design target 1M rows per night on one machine (estimate) | Owner requirement; section 8 |
| R10 | must | Batching to bulk endpoints and file-size limits; batch size per target | Target APIs have bulk endpoints and limits |
| R11 | must | Streaming with bounded memory and backpressure | Files up to ~150 MB |
| R12 | must | Partial-failure recovery: commit per batch, retry only failed records, never re-send written keys | |
| R13 | must | Resumability: a restarted run continues after the last committed batch | Long nightly windows |
| R14 | must | Rate-limit budget shared by all jobs and processes, keyed by (vendor app, company), with minute, hour and day buckets | e.g. freee API limits |
| R15 | must | Concurrency limits per target and globally; job priorities and dependencies | Scale |
| R16 | must | OAuth2 refresh with single-use refresh tokens replaced atomically | freee, Google and others rotate refresh tokens |
| R17 | must | Run history at volume: per-run summary, per-record ledger with retention, metrics (rows / s, failures, 429s) | Audit is the main iPaaS feature to replicate |
| R18 | must | Secrets kept outside conversion code and redacted in logs | Baseline |
| R19 | should | Schedules in Asia/Tokyo; folder-watch triggers | Nightly runs |
| R20 | should | 全銀 (zengin) and other fixed-width formats, measured and sliced in bytes | Bank formats |
| R21 | should | Output splitting by bytes or rows | Target import limits |
| R22 | should | Conversion code versioned in git; the version is stamped on every run | Testability |
| R23 | should | Local UI: preview, dry-run diff, failed rows, validation issues, run history | Business review |
| R24 | should | OpenTelemetry traces and metrics | Observability |
| R25 | could | Optional table-driven shortcut for simple one-to-one field mappings, which still runs as a normal conversion class | Convenience only |
| R26 | could | Multi-user RBAC, SSO, approval chains | Out of v1; if mandatory, consider buying |
| R27 | must | Conversion code does no I/O and is deterministic (run date and parameters are supplied by the framework), so dry runs, resume-by-recompute and tests need no mocks | Same constraint as Apache Beam user code |
| R28 | must | Everything produced from one source row is kept or dropped together; a row that fails produces no partial output | Same model as Spring Batch skip / filter |
| R29 | must | A conversion can be unit-tested by running it directly on fixture input; golden-file test per output | Workato cannot mock loops or conditions |
| R30 | should | Multi-pass support: grouping and sorting that spill to disk (e.g. SQLite) past a memory limit | Aggregation at volume |
| R31 | must | Each validation rule declares its failure behavior: replace (substitute 〓, report, continue), skip (report every error, drop the row) or abort (stop, write nothing) | Owner requirement; section 4 |
| R32 | must | Validation at four stages: input (per source row, before conversion), output (per produced record, before writing), cross-record (e.g. uniqueness, after all rows) and file-level (e.g. trailer totals, after the file is assembled) | Owner requirement |
| R33 | must | Issue report on every run, machine-readable (e.g. JSON Lines) plus CSV for business users, with the fields in section 4 | Business review of errors |
| R34 | must | A skip rule reports every failing row in one run, so the user can fix all errors before rerunning | Fewer reruns |
| R35 | must | Nothing is written until all validation that can abort has passed, so an aborted run writes nothing | No partial output on file or API targets |
| R36 | must | Trailer counts and totals describe only the records actually written | Skipped rows are not counted |
| R37 | must | Every requirement in a conversion spec is identifiable in the code by its spec id, and the code can be read in the spec's order | Owner requirement |
| R38 | must | The run report counts, per spec id, how often each condition was evaluated / matched and each validation passed / failed | Generated traceability |
| R39 | should | Requirements written as tables in the spec (e.g. a fee table) can be expressed as tables in code, with a defined policy for no match and multiple matches | DMN hit policies are a reference |
| R40 | should | CI traceability check: ids in the spec document vs ids in code vs ids exercised by tests | |
| R41 | could | Side-by-side spec and code view in the local UI, generated from the ids | Review aid |

## 3. Scale, cost and verdict (summary)

### Workato per-task pricing at this volume

Assumptions: 10 jobs a night, 5,000 rows each (low) or 20,000 rows each (high).

| | Low: 50,000 rows / night | High: 200,000 rows / night |
|---|---|---|
| A. Per-row loop, 3 actions per row (1 Task per iteration) | 150,000 Tasks / night; 4.5M / month | 600,000 Tasks / night; 18M / month |
| B. Batched: 2,000-row batches, 3 bulk actions per batch | 90 Tasks / night; 2,700 / month | 300 Tasks / night; 9,000 / month |
| Largest published self-service tier | $1,275 / month for 50,000 credits | same |
| Task-to-credit rate | Not published | Not published |
| Hypothetical, if 1 Task = 1 credit | A: ~90 × the largest tier, so an Enterprise contract (price not published). B: fits the $100 tier | A: ~360 × the largest tier. B: fits the $275 tier |

Batching changes the cost by three orders of magnitude, but batching in Workato pushes the row logic into formula mode or Ruby snippet steps (Ruby 2.7, allowlisted methods, 30 s limit), which is where the GUI stops helping. Workato also counts the successful steps of failed jobs.

### Other tools and a custom build

| Option | Price | Note |
|---|---|---|
| n8n | Per workflow execution, not per step; Business 667 € / month annual; self-hostable | One execution per file or batch keeps this small |
| ASTERIA Warp | Standard license 480万円, support 15% / year; subscription Standard 20万円 / month, Enterprise 24万円 / month | Not per row |
| DataSpider Servista 5 | Basic 360万円, Advanced 610万円 and up; monthly from 20万円 | Not per row |
| Airbyte | Cloud from $20 / month; Core self-host free (ELv2) | Extract-load, not row reshaping |
| Custom platform | v1 6–12 人月 (estimate) × 80–120万円 / 人月 = 480万–1,440万円 (estimate), plus conversion work per flow | Machine cost negligible at this volume |

### Where connectors carry hidden value

Workato connectors are worth more than a thin API wrapper when a target has OAuth with rotating refresh tokens, frequent API version changes, large or awkward APIs (SAP RFC, NetSuite and similar), or needs an on-prem agent to reach files and databases behind a firewall. For targets with a small, stable REST API (most Japanese accounting and banking file formats are files, not APIs), the connector adds little that a Ruby HTTP client plus R14 and R16 does not.

### Where GUI tools break down

Evidence gathered: Workato community posts on recipe sprawl and nested loops, Workato's lookup tables returning only the first match, limited test automation (no mocking of loops or conditions), and DataSpider's own guide showing per-record loops degrading badly (replacing one with a mapper cut 100,000 rows from 126 s to 1 s). Zengin header / data / trailer / end files need four mappers and an aggregated stream variable in ASTERIA. GUI tools do handle simple conditional filters, joins and aggregation well.

### Verdict (tentative)

Build the conversion core as a custom Ruby platform. Its cost is in the same range as an EAI license and has no per-row charge; it gives real tests, git history, explicit encoding control and requirement traceability, which are the weak points of the GUI tools. Reconsider buying (or using Workato for the connector layer only) if many SaaS targets with churning APIs appear, or if RBAC / approval workflows (R26) become mandatory in v1.

## 4. Validation semantics

### Stages

1. Input validation: per source row, before conversion (required fields, formats).
2. Conversion: the conversion code can also find that a row cannot be converted (e.g. a lookup has no entry). It can also filter a row out because a requirement says so (e.g. 保留 payments are not transferred); a filtered row is traced but is not an issue.
3. Output validation: per produced record, before writing (target field formats, byte lengths, encoding substitutions under R2, target schema).
4. Cross-record validation: after all rows (e.g. one transfer per payee per file).
5. File-level validation: on the assembled output (e.g. trailer count and total equal the details).

### Declared failure behaviors

Each rule declares one behavior in its definition. There is no run-level switch.

| Behavior | Used for | Effect |
|---|---|---|
| replace | Encoding errors: undecodable input bytes, characters not writable in the target encoding (R2) | The value is replaced with 〓, the issue is reported, and the row continues |
| skip | Validation errors at the input, conversion, output and cross-record stages | Every rule is still evaluated and reported; the affected rows produce no output (R28); a cross-record failure drops every row in the group |
| abort | Everything else: duplicate master keys, malformed or empty CSV, file-level checks, unexpected exceptions | The run stops and nothing is written |

Further points:

- Abort writes nothing (R35): no file is renamed into place, no API call is made, the ledger is untouched. Only write-time failures (network, auth) can leave partial API writes; those are in the ledger and a rerun skips them.
- Trailers are computed from accepted records only (R36); the file-level check then verifies the assembled file, which also catches code bugs.
- Idempotency ledger: only records actually written enter it. Skipped rows are absent, so a corrected rerun writes them.
- Dry run performs all validation and produces the same issue report.

### Issue report fields

| Field | Content |
|---|---|
| run, file | Run id; file name (SHA-256 in the run header) |
| row | Source line number; empty for file-level issues |
| output, field | Output name and column / record field |
| rule | Plain rule name, mapped to spec ids such as OUT-1 or CV-2 in the README (see zengin-spec.md) |
| behavior | replace, skip or abort |
| message | The spec's wording |
| value | Offending value; masked for fields marked sensitive (e.g. 口座番号) |
| action | replaced, skipped or aborted |

## 5. Encoding (Ruby facts, verified on the box)

Shift_JIS and Windows-31J (CP932) are different encodings in Ruby, and they map several common characters differently:

| Character | Encode to Shift_JIS | Encode to Windows-31J |
|---|---|---|
| 〜 U+301C WAVE DASH | 0x8160 | raises Encoding::UndefinedConversionError |
| ～ U+FF5E FULLWIDTH TILDE | raises | 0x8160 |
| − U+2212 MINUS SIGN | 0x817C | raises |
| － U+FF0D FULLWIDTH HYPHEN-MINUS | raises | 0x817C |
| ① U+2460 | raises | 0x8740 (NEC special character) |
| ㈱ U+3231 | raises | 0x878A |
| 髙 U+9AD9 | raises | 0xFBFC (IBM extension) |
| ❗ U+2757 | raises | raises |

Consequences: the same byte 0x8160 decodes to 〜 from Shift_JIS but to ～ from Windows-31J, so a round trip through the "wrong" label changes characters. Files from Windows systems are almost always Windows-31J even when labelled Shift_JIS; the platform should treat the label as configuration (R1), not guess.

Ruby options for unmappable characters on encode:

| Option | Reports | Substitutes | Records which character | Notes |
|---|---|---|---|---|
| `String#encode` default | First failure only (raises) | No | Message only | stdlib |
| `encode(undef: :replace, replace: "〓")` | No | Yes | No | Silent; does not meet R2 alone |
| `encode(fallback: proc_or_hash)` | Every character | Yes | Yes (the proc sees each character; a closure can record row and column) | stdlib; meets R2 |
| `Encoding::Converter#primitive_convert` loop | Every character | Yes (`insert_output`) | Yes, with byte position | stdlib, verbose; useful for streaming |

For decode (R3), `String#valid_encoding?` and `encode` with the default (raising) behaviour give strict detection; `scrub` is the silent alternative to avoid. An explicit map such as U+301C → U+FF5E for Windows-31J targets can be applied by the fallback hash before substitution.

## 6. Non-linear conversions: how common, and how tools handle them

| Pattern | Evidence | Prevalence |
|---|---|---|
| Conditional output / filter | ASTERIA Warp 条件付きレイヤー evaluated per row; DataSpider 条件による抽出 | Primitive in every Japanese EAI tool checked |
| Lookup / join against another table | Waha! 参照ビューフィルタ and 結合ビューフィルタ; DataSpider 結合処理; Workato lookup tables return the first match only | Primitive everywhere |
| Record-type switch / one-to-many | Waha! 分割 and 縦展開; DataSpider スイッチ判定 | Primitive, but switching output layout per row usually needs several flows or code |
| Aggregation | Waha! 集計ビューフィルタ; DataSpider 集計処理 | Primitive |
| Multi-record-type files | Zengin header / data / trailer / end; X12 and IDoc are hierarchical | Possible in GUIs, verbose |
| Per-record loops at volume | DataSpider guide: 100,000 rows 126 s → 1 s when a loop is replaced by a mapper | Performance trap in GUI tools |

The platform needs, at minimum: lookups preloaded and indexed before rows are processed (with a duplicate-key policy: error, first or all), several named outputs per run each with its own record types, layout and encoding, zero-to-many records per source row, header and trailer records derived from accepted details, and multi-pass access (re-reading the input, or grouping / sorting with spill to disk).

## 7. Prior art (neutral notes; nothing here is a recommendation)

Ruby and frameworks with a similar "framework runs your class" shape:

- Kiba ETL (Ruby): the runner instantiates source, transform and destination classes. A transform's `process(row)` returns a row or nil and may yield several rows; `close` may yield final rows (useful for aggregates). Not built in: named multiple outputs, row-scoped rollback, idempotency ledgers, checkpoints, rate budgets, declared failure behaviors. Kiba Pro (€950 / year excl. VAT) adds parallel transforms, a Sequel SQL source, bulk lookup and bulk insert / upsert.
- Rails callbacks and Active Job: before / after / around hooks; `retry_on` declared on the job class.
- Rails validations and ActiveModel::Errors: per-attribute structured errors (`errors.add(attribute, type, options)`); `strict: true` raises instead of collecting. Model-centric; no row or file context.
- dry-schema / dry-validation: a schema checks shape and types, then rules add business failures. Verified: a rule is skipped when its key already failed the schema.
- Trailblazer operations: named steps on success / failure tracks, with tracing.
- Apache Beam DoFn (Java / Python): framework-managed lifecycle, tagged additional outputs, side inputs, and user code that must tolerate retries.
- Spring Batch (Java): chunk-oriented read / process / write; a processor returning null filters a record; skip limits; restartable steps.
- Singer SDK and Airbyte CDK (Python): stream classes yield records; the framework owns state, bookmarks and cursors.
- dbt Python models: a function receives a context and returns a DataFrame; other models are injected.
- Embulk: input, filter and output plugins with preview; in maintenance mode since Nov 2025 per its maintainer.
- ASTERIA Warp and DataSpider SDKs: custom components and adapters are Java classes run by the engine.

Requirement-traceability prior art:

- DMN decision tables: hit policies Unique (default), Any, First, Rule order, Collect.
- Gherkin / Cucumber: plain-language scenarios linked to code by step definitions.
- RSpec metadata and `--tag`: arbitrary metadata on examples, filterable from the command line (e.g. tagging an example with the spec id it covers).

## 8. Ruby measurements on the box (indicative)

| Test | Result |
|---|---|
| Encode 1M cells to Windows-31J, 1% containing 〜, recording each failure with a fallback proc | 1,798 ms |
| Encode 1M cells, no checks | 931 ms |
| Parse a 500k-row Windows-31J CSV (52 MB) with `CSV.foreach`, streaming | 7.7 s, 20 MB RSS |

At 1M rows a night, parsing and encoding cost well under a minute on one machine; the bottleneck will be target APIs and their rate limits (R14), not Ruby.

## 9. Open questions

1. How the CI check (R40) finds the mapping between plain rule names and spec ids.
2. Is "validate and convert everything, then write" (R35) acceptable for the largest files, given the spill-to-disk cost, or should some jobs stream with a different guarantee?
3. Error-ratio threshold default, and whether it counts rows or issues.
4. Idempotency key default (hash of job, input file digest, source line, occurrence and output) vs business keys per output.
5. Job runner: Sidekiq, GoodJob or Solid Queue; SQLite vs PostgreSQL for ledgers and rate buckets.
6. Scope of the local UI in v1 (R23, R41).
7. Which targets need connectors beyond HTTP (on-prem agent, SAP)?

## 10. Sources

- Workato Free and Pro billing (docs.workato.com): https://docs.workato.com/en/pricing/self-service/self-service.html
- Workato pricing editions (workato.com): https://www.workato.com/pricing
- Workato Tasks usage (docs.workato.com): https://docs.workato.com/recipes/tasks.html
- Workato usage metrics (docs.workato.com): https://docs.workato.com/en/pricing/usage-metrics
- Workato: estimate usage (docs.workato.com): https://docs.workato.com/en/pricing/estimate
- Workato on-prem New CSV file trigger (docs.workato.com): https://docs.workato.com/en/connectors/on-prem-files/trigger-new-csv.html
- Workato WEL encoding functions (docs.workato.com): https://docs.workato.com/en/wel/stdlib/encoding
- Workato freee会計 connector (workato.com): https://www.workato.com/ja-JP/integrations/freee%E4%BC%9A%E8%A8%88
- Workato: Ruby snippets connector (docs.workato.com): https://docs.workato.com/en/connectors/ruby-snippets-by-workato
- Workato connector quotas (Python) (docs.workato.com): https://docs.workato.com/en/connectors/limits
- Workato lookup tables (docs.workato.com): https://docs.workato.com/en/features/lookup-tables.md
- Workato recipe functions (docs.workato.com): https://docs.workato.com/connectors/recipe-functions
- Workato Test Automation (docs.workato.com): https://docs.workato.com/en/test-automation.md
- Workato RLCM: exporting packages (docs.workato.com): https://docs.workato.com/en/recipe-development-lifecycle/export.html
- Workato connector SDK: RSpec (docs.workato.com): https://docs.workato.com/en/developing-connectors/sdk/cli/reference/rspec-commands
- Workato SAP RFC connector (docs.workato.com): https://docs.workato.com/connectors/sap/sap-connector
- Workato community: mistakes builders made (community.workato.com): https://community.workato.com/x/general/msg_Jlf3IbzFLxhM/what-is-one-mistake-you-made-building-in-workato-t
- G2: Workato reviews (g2.com): https://www.g2.com/products/workato/reviews
- r/workato: Workato Review (reddit.com): https://www.reddit.com/r/workato/comments/1rr6l94/workato_review/
- r/workato: Help Needed (reddit.com): https://www.reddit.com/r/workato/comments/1oitsar/help_needed_please/
- r/Netsuite: Workato with NetSuite (reddit.com): https://www.reddit.com/r/Netsuite/comments/1x7tmno/workato_with_netsuite/
- Celigo: Workato alternatives (competitor) (celigo.com): https://www.celigo.com/blog/workato-alternative/
- 【Workato】CSVファイルの文字化け (qiita.com): https://qiita.com/chef_hesos/items/5af0622ac745f60ff74e
- n8n pricing (n8n.io): https://n8n.io/pricing/
- n8n LICENSE (Sustainable Use License) (github.com): https://github.com/n8n-io/n8n/blob/master/LICENSE.md
- n8n feature request: Shift-JIS (community.n8n.io): https://community.n8n.io/t/i-want-shift-jis-to-be-added-to-the-encoding-options/80890
- Airbyte pricing (airbyte.com): https://airbyte.com/pricing
- Airbyte Core quickstart (docs.airbyte.com): https://docs.airbyte.com/platform/using-airbyte/getting-started/oss-quickstart
- Redpanda Connect licensing (docs.redpanda.com): https://docs.redpanda.com/redpanda-connect/get-started/licensing/
- Redpanda Connect CSV input (docs.redpanda.com): https://docs.redpanda.com/redpanda-connect/components/inputs/csv/
- Bento (MIT fork) (github.com): https://github.com/warpstreamlabs/bento
- Singer specification (hub.meltano.com): https://hub.meltano.com/singer/spec/
- ASTERIA Warp: 条件付きレイヤー (help.asteria.com): https://help.asteria.com/documentation/warp/ja/current/flow/designer/guide/mapper_layer_condition.html
- ASTERIA Warp 固定長（全銀） (qiita.com): https://qiita.com/KWYM/items/30305ef1f8c0eb7ae777
- DataSpider: 条件による抽出 (doc.dataspidercloud.com): https://doc.dataspidercloud.com/latest/help/ja/mapper/document/logic/ifLoop.html
- DataSpider Servista 開発の手引き (saison-technology.com): https://www.saison-technology.com/service/.assets/DSS_development_guide_202505.pdf
- Waha! Transformer catalog (unirita.co.jp): https://www.unirita.co.jp/dcms_media/other/waha_catalog_1808.pdf
- Waha! Transformer: 8 use cases (waha-transformer.com): https://waha-transformer.com/topics/column/waha-8-examples
- IPA DX白書2023: IT人材の所属 日米比較 (ipa.go.jp): https://www.ipa.go.jp/archive/press/2022/press20230316-2.html
- ASTERIA Warp subscription vs license (asteria.com): https://www.asteria.com/jp/warp/feature/subscription/
- ASTERIA Warp lineup and prices (asteria.com): https://www.asteria.com/jp/warp/lineup/
- DataSpider Servista 5 prices (saison-technology.com): https://www.saison-technology.com/company/news/20251217_DSS5/
- DataSpider Servista price list (PDF) (hulft.com): https://www.hulft.com/application/files/7117/3709/7723/DSS_price_45sp1_202502.pdf
- 青森県 データ連携基盤 落札 (pref.aomori.lg.jp): https://www.pref.aomori.lg.jp/soshiki/seisaku/dxsuishin/datarenkei_nyusatsu.html
- 大阪市 データ連携ツール導入 入札経過調書 (city.osaka.lg.jp): https://www.city.osaka.lg.jp/ictsenryakushitsu/cmsfiles/contents/0000512/512329/202606_nyuusatukekka_0601.pdf
- 静岡市 統合データ基盤構築 落札公告 (city.shizuoka.lg.jp): https://www.city.shizuoka.lg.jp/documents/55575/20250801shihogougai.pdf
- 総務省 高信頼データ連携基盤構築事業 (aggregator of p-portal) (nyusatsu-yoho.jp): https://nyusatsu-yoho.jp/notice/39927cecd0a7/
- 日経xTECH: SE人月単価 survey (xtech.nikkei.com): https://xtech.nikkei.com/atcl/nxt/column/18/00441/091800004/?P=8
- ITR: システム技術者の契約単価2025 (itr.co.jp): https://www.itr.co.jp/report-library/r-22512u
- 経済調査会: 技術者料金調査 (zai-keicho.or.jp): https://www.zai-keicho.or.jp/data/pdf/software/EIRR_vol%2012.pdf
- freee: CSVファイルが文字化けした場合 (support.freee.co.jp): https://support.freee.co.jp/hc/ja/articles/115002727126
- freee: 明細アップロード (support.freee.co.jp): https://support.freee.co.jp/hc/ja/articles/202847120
- freee: アップロードする明細を用意する (support.freee.co.jp): https://support.freee.co.jp/hc/ja/articles/202847810
- freee請求書 API schema (rate limits) (github.com/freee): https://raw.githubusercontent.com/freee/freee-api-schema/master/iv/open-api-3/api-schema.yml
- freee: token lifetime (developer.freee.co.jp): https://developer.freee.co.jp/reference/faq/token_lifetime
- freee: token endpoint rate limit notice (developer.freee.co.jp): https://developer.freee.co.jp/news/8711
- MoneyForward: 取引明細をインポート (biz.moneyforward.com): https://biz.moneyforward.com/support/account/guide/import/im01.html
- MoneyForward Plus: 仕訳インポート (biz.moneyforward.com): https://biz.moneyforward.com/support/ac-plus/guide/journal2/import2.html
- MoneyForward Plus: 50,000-row limit (biz.moneyforward.com): https://biz.moneyforward.com/support/ac-plus/news/new-feature/20260709.html
- MUFG信託: 総合振込（全銀協規定形式） (tr.mufg.jp): https://www.tr.mufg.jp/houjin/mbd/manual/pdf/manual05.pdf
- 第四北越銀行: 総合振込ファイル (dhbk.co.jp): https://www.dhbk.co.jp/business/efficiency/ib/pdf/sougou_furikomi_zenginkyou.pdf
- Yamato B2クラウド: 文字コード FAQ (b-faq.kuronekoyamato.co.jp): https://b-faq.kuronekoyamato.co.jp/app/answers/detail/a_id/406/
- Shopify: importing products with CSV (help.shopify.com): https://help.shopify.com/en/manual/products/import-export/import-products
- Shopify API versioning (shopify.dev): https://shopify.dev/docs/api/usage/versioning
- Amazon SP-API rate limits (developer-docs.amazon.com): https://developer-docs.amazon.com/sp-api/docs/usage-plans-and-rate-limits
- FHIR Bulk Data export (build.fhir.org): https://build.fhir.org/ig/HL7/bulk-data/en/export.html
- CMS: HIPAA adopted standards (cms.gov): https://www.cms.gov/priorities/key-initiatives/burden-reduction/administrative-simplification/hipaa/adopted-standards-operating-rules
- Orderful: 945 Warehouse Shipping Advice (docs.orderful.com): https://docs.orderful.com/v3/docs/945-warehouse-shipping-advice
- NTT東日本: INSネット 2028年12月終了 (business.ntt-east.co.jp): https://business.ntt-east.co.jp/column/denwa/isdn.html
- GS1 Japan: 流通BMS導入の手引き (gs1jp.org): https://www.gs1jp.org/ryutsu-bms/info/pdf/tebiki.pdf
- SAP: IDoc structure (help.sap.com): https://help.sap.com/saphelp_aii710/helpdata/en/dc/6b826243d711d1893e0000e8323c4f/content.htm
- Salesforce Bulk API limits (developer.salesforce.com): https://developer.salesforce.com/docs/atlas.en-us.salesforce_app_limits_cheatsheet.meta/salesforce_app_limits_cheatsheet/salesforce_app_limits_platform_bulkapi.htm
- HubSpot API usage guidelines (developers.hubspot.com): https://developers.hubspot.com/docs/developer-tooling/platform/usage-guidelines
- Stripe idempotent requests (docs.stripe.com): https://docs.stripe.com/api/idempotent_requests
- デジタル庁: 行政データの機械可読性ルール (github.com/digital-go-jp): https://github.com/digital-go-jp/machine_readability_rule
- 尼崎市: 添付ファイルの文字コード (city.amagasaki.hyogo.jp): https://www.city.amagasaki.hyogo.jp/opendata/1000081/1023309.html
- GOV.UK: using CSV file format (gov.uk): https://www.gov.uk/guidance/using-csv-file-format
- Ruby Encoding::Converter (docs.ruby-lang.org): https://docs.ruby-lang.org/en/3.3/Encoding/Converter.html
- Solid Queue (SQLite, MySQL, PostgreSQL) (github.com/rails): https://github.com/rails/solid_queue
- GoodJob (PostgreSQL) (github.com): https://github.com/bensheldon/good_job
- smarter_csv (github.com): https://github.com/tilo/smarter_csv
- Kiba ETL README (status: done) (github.com/thbar): https://github.com/thbar/kiba
- kiba gem versions (rubygems.org): https://rubygems.org/gems/kiba
- Kiba StreamingRunner source (github.com/thbar): https://github.com/thbar/kiba/blob/master/lib/kiba/streaming_runner.rb
- Kiba wiki: implementing ETL transforms (github.com/thbar): https://github.com/thbar/kiba/wiki/Implementing-ETL-transforms
- Kiba Pro (kiba-etl.org): https://www.kiba-etl.org/kiba-pro
- Rails: Active Record callbacks (guides.rubyonrails.org): https://guides.rubyonrails.org/active_record_callbacks.html
- Rails: Active Job basics (guides.rubyonrails.org): https://guides.rubyonrails.org/active_job_basics.html
- Apache Beam programming guide (ParDo, DoFn) (beam.apache.org): https://beam.apache.org/documentation/programming-guide/
- Spring Batch: ItemProcessor (docs.spring.io): https://docs.spring.io/spring-batch/reference/processor.html
- Spring Batch: configuring skip logic (docs.spring.io): https://docs.spring.io/spring-batch/reference/step/chunk-oriented-processing/configuring-skip.html
- Spring Batch: configuring a step for restart (docs.spring.io): https://docs.spring.io/spring-batch/reference/step/chunk-oriented-processing/restart.html
- Singer SDK: Stream class (sdk.meltano.com): https://sdk.meltano.com/en/latest/classes/singer_sdk.Stream.html
- Airbyte Python CDK: incremental streams (docs.airbyte.com): https://docs.airbyte.com/platform/connector-development/cdk-python/incremental-stream
- dbt Python models (docs.getdbt.com): https://docs.getdbt.com/docs/build/python-models
- Embulk into the maintenance mode (embulk.org): https://www.embulk.org/articles/2025/11/10/embulk-into-the-maintenance-mode.html
- Redpanda Connect: Bloblang (docs.redpanda.com): https://docs.redpanda.com/redpanda-connect/guides/bloblang/about/
- ASTERIA Warp コンポーネント開発者ガイド (help.asteria.com): https://help.asteria.com/documentation/warp/ja/current/flow/sdk/guide/ComponentGuide2.html
- ASTERIA Warp: フローの中でJavaコードを実行するには (support.asteria.com): https://support.asteria.com/hc/ja/articles/115001371448
- DataSpider SDK と Eclipse 開発環境 (qiita.com): https://qiita.com/dataspider-fan/items/64440c41ab458e01497c
- Ruby Data class (docs.ruby-lang.org): https://docs.ruby-lang.org/en/3.3/Data.html
- Rails: Active Record validations (guides.rubyonrails.org): https://guides.rubyonrails.org/active_record_validations.html
- ActiveModel::Errors API (api.rubyonrails.org): https://api.rubyonrails.org/classes/ActiveModel/Errors.html
- dry-validation: rules (dry-rb.org): https://dry-rb.org/gems/dry-validation/1.10/rules/
- Trailblazer: operation (trailblazer.to): https://trailblazer.to/2.1/docs/operation/
- Camunda: DMN decision table hit policies (docs.camunda.io): https://docs.camunda.io/docs/components/modeler/dmn/decision-table-hit-policy/
- Gherkin reference (cucumber.io): https://cucumber.io/docs/gherkin/reference/
- Cucumber: step definitions (cucumber.io): https://cucumber.io/docs/cucumber/step-definitions/
- RSpec: user-defined metadata (rspec.info): https://rspec.info/features/3-13/rspec-core/metadata/user-defined/
- RSpec: --tag option (rspec.info): https://rspec.info/features/3-13/rspec-core/command-line/tag/
