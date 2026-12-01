# Worked example: 支払予定 → 総合振込 (zengin) and 仕訳

The conversion implemented by the converter in `lib/`. It is written the way a business analyst would write it. The ids (IN-, CV-, OUT-, FILE-) are spec ids; the converter names each rule in plain words, and the README maps them to these ids. Fee amounts are illustrative, not any bank's tariff. Where this spec and a bank's 全銀 format document disagree, the bank document wins.

## 1. Inputs

### 支払予定 (payments): `spec/fixtures/payments.csv`

Windows-31J, CRLF, comma-separated, header row, amounts may contain commas and are then quoted.

| Column | Meaning |
|---|---|
| 取引先コード | Payee code, key into the account master |
| 支払金額 | Gross amount in yen, integer, optional thousands commas |
| 状態 | Empty = normal; 保留 = on hold |
| 摘要 | Free-text memo, copied to the 仕訳 output |

### 取引先口座マスタ (account master lookup): `spec/fixtures/accounts.csv`

UTF-8, LF, header row. One row per payee; duplicate 取引先コード in the master is an error at load time.

| Column | Meaning |
|---|---|
| 取引先コード | Key |
| 取引先名 | Payee name (kanji allowed), used in 仕訳 |
| 銀行コード, 支店コード | 4 and 3 digits |
| 預金種目 | 1 = 普通, 2 = 当座 |
| 口座番号 | 7 digits; sensitive (mask in reports) |
| 受取人名カナ | Payee name for the bank, must be 全銀 characters |
| 手数料負担 | 先方 = payee bears the transfer fee (deducted from the transfer); 当方 = we bear it |

### Run parameters

| Parameter | Example value |
|---|---|
| 依頼人コード (client code) | 1234567890 |
| 依頼人名 | ｻﾝﾌﾟﾙｼﾖｳｼﾞ(ｶ |
| 振込指定日 | 2026-11-25 (written as MMDD 1125 in the header) |
| 仕向銀行コード / 支店コード / 預金種目 / 口座番号 | 0005 / 001 / 1 / 7777777 |

### 振込手数料表 (fee table, illustrative)

| Same bank as ours? | Amount | Fee |
|---|---|---|
| yes | under 30,000 | 110 |
| yes | 30,000 or more | 330 |
| no | under 30,000 | 440 |
| no | 30,000 or more | 660 |

Exactly one row must match; no match or more than one match is a bug in the table.

## 2. Input validation

| Id | Behavior | Requirement |
|---|---|---|
| IN-1 | skip | 取引先コード is required (not blank) |
| IN-2 | skip | 支払金額 is a whole number of yen, digits with optional thousands commas |
| IN-3 | skip | 摘要 should not be empty |

## 3. Conversion rules

| Id | Requirement |
|---|---|
| CV-1 | A payment whose 状態 is 保留 is not transferred. This is a filter, not an error: no output, no issue, but it is counted in the trace. |
| CV-2 | The payee's account is taken from 取引先口座マスタ by 取引先コード. If there is no entry, the row cannot be converted (skip). |
| CV-3 | If 手数料負担 is 先方, the fee from the fee table (CV-4) is deducted from the amount; otherwise the fee is 0. |
| CV-4 | The fee is looked up in 振込手数料表 by "same bank as ours" (payee 銀行コード equals our 仕向銀行コード) and the gross amount. |
| CV-5 | Each converted payment produces one zengin data record (type 2) with the payee's bank, branch, account type, account number, 受取人名カナ, the net amount (gross − fee) and 取引先コード as 顧客コード. |
| CV-6 | Each converted payment also produces one 仕訳 line (section 5). |
| CV-7 | The file starts with one header record (type 1) built from the run parameters: 種別コード 21 (総合振込), コード区分 0, 依頼人コード, 依頼人名, 振込指定日 (MMDD), 仕向銀行 / 支店 / 預金種目 / 口座番号. |
| CV-8 | After the data records comes one trailer record (type 8) with the count and total net amount of the data records actually written, then one end record (type 9). |

## 4. Output validation

| Id | Stage | Behavior | Requirement |
|---|---|---|---|
| OUT-1 | output (zengin data) | skip | 受取人名カナ uses only 全銀 characters (half-width katakana, digits, upper-case A–Z, space and `( ) . -`; simplified here) and is at most 30 bytes in Shift_JIS |
| OUT-2 | output (zengin data) | skip | 振込金額 is between 1 and 9,999,999,999 yen |
| OUT-3 | cross-record (zengin data) | skip | At most one transfer per 取引先コード per file |
| OUT-4 | output (仕訳) | replace | Characters that cannot be written in Windows-31J are replaced with 〓 and reported with field and codepoint (R2) |
| FILE-1 | file (zengin) | abort | The trailer's count and total equal the data records in the file |

## 5. Outputs

### 総合振込 file

Fixed-width 120-byte records, Shift_JIS (in practice only half-width characters), CRLF, record types 1 (header), 2 (data, one per payment), 8 (trailer), 9 (end). Field positions follow the bank's 全銀 specification; the converter renders a simplified layout with fields sliced by bytes.

### 仕訳 (journal) CSV

Windows-31J, CRLF, header row. One line per data record written to the zengin file, so it matches what was transferred.

| Column | Source |
|---|---|
| 日付 | 振込指定日 as YYYY-MM-DD |
| 取引先コード | input |
| 取引先名 | account master |
| 支払金額 | gross |
| 振込手数料 | fee deducted (0 if 当方) |
| 振込金額 | net |
| 摘要 | input |

Which ledger accounts (買掛金, 普通預金, 支払手数料) the accounting system needs is out of scope for this example.

## 6. Fixture data

`spec/fixtures/payments.csv` (shown here in UTF-8; the file is Windows-31J with CRLF). Line numbers are file lines; line 1 is the header.

| Line | 取引先コード | 支払金額 | 状態 | 摘要 | What it exercises |
|---|---|---|---|---|---|
| 2 | A01 | "120,000" | | 11月分～ | Same bank, payee bears fee, ≥30,000 → fee 330. ～ is byte 0x8160, which decodes to U+FF5E under Windows-31J (and to U+301C if the file were wrongly read as Shift_JIS) |
| 3 | A02 | 25000 | 保留 | 保留中 | CV-1 filter |
| 4 | A03 | 25000 | | (empty) | IN-3 → skipped, so it never forms a duplicate pair with line 8 (OUT-3) |
| 5 | Z99 | 1000 | | 不明 | CV-2: no account |
| 6 | A04 | 50000 | | 11月分 | Other bank, payee bears fee → 660; 受取人名カナ is kanji (山田商店) → OUT-1 |
| 7 | (empty) | 3000 | | コードなし | IN-1; also has no account |
| 8 | A03 | "8,000" | | 追加 | 当方 → fee 0; payee name 𠮷野商事 cannot be written in Windows-31J → OUT-4 replace in 仕訳 |
| 9 | A01 | 12x | | 誤入力 | IN-2; amount cannot be parsed, so the row cannot be converted |

`spec/fixtures/accounts.csv` (UTF-8):

| 取引先コード | 取引先名 | 銀行 | 支店 | 種目 | 口座番号 | 受取人名カナ | 手数料負担 |
|---|---|---|---|---|---|---|---|
| A01 | ㈱サンプル | 0005 | 001 | 1 | 1234567 | ｻﾝﾌﾟﾙ(ｶ | 先方 |
| A03 | 𠮷野商事 (U+20BB7, not in Windows-31J) | 0009 | 100 | 1 | 7654321 | ﾃｽﾄｼﾖｳｼﾞ | 当方 |
| A04 | 山田商店 | 0009 | 200 | 1 | 1111111 | 山田商店 (invalid on purpose) | 先方 |

## 7. Expected results

Each rule declares one behavior:

- **replace**: a value that cannot be decoded or written is replaced with 〓, the issue is reported, and the row continues.
- **skip**: the issue is reported and the row produces no output. Every rule is still evaluated, so one run lists every error to fix.
- **abort**: the run stops and writes nothing (duplicate 取引先コード in the master, malformed or empty CSV, FILE-1, unexpected exceptions).

Running the fixtures gives status `completed` and these issues:

| Line | Id | Behavior | Value |
|---|---|---|---|
| 4 | IN-3 | skip | (empty 摘要) |
| 5 | CV-2 | skip | Z99 |
| 6 | OUT-1 | skip | 山田商店 |
| 7 | IN-1 | skip | (blank 取引先コード) |
| 8 | OUT-4 | replace | U+20BB7 in 取引先名 |
| 9 | IN-2 | skip | 12x |

Line 3 is 保留 and is filtered by CV-1 without an issue. Because line 4 is skipped, line 8 is the only A03 transfer and OUT-3 passes.

Output:

- Header (type 1).
- Data: A01: 120,000 − 330 = 119,670; A03: 8,000 − 0 = 8,000.
- Trailer: count 2, total 127,670. FILE-1 passes. End record (type 9).
- 仕訳: 2 lines. A01, ㈱サンプル, 120000, 330, 119670, 11月分～ (～ written as 0x8160); A03, 〓野商事, 8000, 0, 8000, 追加.

Trace: CV-1 is evaluated 5 times (rows whose input checks passed) and matches once (line 3).

## 8. Edge cases to add when the basics work

- Amount exactly 30,000 and 29,999 (fee table boundaries); an amount that becomes ≤ 0 after the fee (OUT-2).
- 受取人名カナ exactly 30 bytes and 31 bytes.
- A BOM or a stray UTF-8 file labelled Windows-31J (R1, R3: invalid bytes must be reported with the line number).
- A file read with the wrong label (Shift_JIS instead of Windows-31J): ～ becomes U+301C and then cannot be written to the Windows-31J 仕訳 file.
- Duplicate 取引先コード in the account master (load-time error).
- An empty file (header only): header, trailer with count 0, end record? Or no file at all? (open)
- Error ratio above a threshold.
- Rerun after fixing line 6: only line 6's records are new; idempotency keys skip line 2.
