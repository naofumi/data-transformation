# Simple converter (example job)

A second conversion that uses **only** `lib/conversion`. It does not load anything under `lib/zengin`.

## What it does

`orders.csv` + `customers.csv` → shipping-label CSV lines.

Rules:

| Rule | Behavior |
|---|---|
| Quantity positive | skip |
| Customer exists | skip |
| Order id unique per file | skip (finalize accumulator) |

## Run

From the repo root:

```bash
ruby examples/simple_converter/run.rb
```

Expected: labels for `O1` only. `O2` unknown customer, `O3` qty 0, both `O4` rows dropped as duplicates.
