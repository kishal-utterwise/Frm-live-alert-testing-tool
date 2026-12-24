# FRM live-alert test UI (A1.1 / A1.4 / A1.5 / A1.7)

Local test page: type a transaction, send it to FRM's live evaluate API, and see step by step what
happened (rules started, state before, rule decision, alerts + evidence, FRM_TXN_24H write,
account-summary diff, final decision).

## Start

Easiest: double-click **`Start FRM Test UI.cmd`** in this folder. It builds, starts the site and opens
http://localhost:5199 in the browser (if it is already running it only opens the browser). Close its
window to stop the site. Needs `CONFIG_KEY` set as a Windows user environment variable.

Or from PowerShell:

```powershell
$env:CONFIG_KEY = "<key>"        # same key FRM uses
powershell -ExecutionPolicy Bypass -File .\start.ps1
```

Open http://localhost:5199 (port can be changed with env var `FRM_TEST_UI_PORT`).

## Setup on a new PC

Git carries only this tool. The rest must be put on the PC once:

1. Install Git, the .NET SDK (8 or newer) and the ASP.NET Core 8 runtime.
2. Clone this repo and `cbs_2.0_backend` (same branch as the old PC). Any folder works; if the backend is not at
   `D:\CBS\cbs_2.0_backend` or next to this folder, the first start asks for its path and remembers it in `local-settings.json`.
3. Copy `bankconfigOracle.enc` from the old PC into the backend folder. Never commit it.
4. Set the key once: `[Environment]::SetEnvironmentVariable("CONFIG_KEY", "<key>", "User")`
5. Have Oracle `FRM_DB` on `localhost:1521` with the same tables and data (Data Pump export/import from the old PC).
6. Start FRM, then double-click `Start FRM Test UI.cmd`.

Optional overrides: env vars `FRM_BACKEND_DIR` and `FRM_CONFIG_FILE`.

## Needs

- `CONFIG_KEY` env var. The tool decrypts `bankconfigOracle.enc` (next to or inside the backend folder) the same way FRM's Program.cs does
  and uses the `FRM` section's connection string. It never prints, logs or sends that string.
- Oracle FRM_DB on `localhost:1521/FRM_DB`. The tool refuses to start for any other database.
- FRM running (default `http://localhost:5007`, editable in the page header). Only the
  `Authorization` header must exist; the tool sends `Bearer test`.
- .NET 8 SDK/runtime.

## Using the page

1. **Who**: pick an account; the customer list shows the customers linked to it (ACCOUNT_CUSTOMER).
   "+ Create new test account & customer" inserts a new CUSTOMER_DETAILS, ACCOUNT (`TSTUI...`, same branch,
   opened today) and ACCOUNT_CUSTOMER row in FRM_DB, so a test can start on an account with no rule state.
2. **What**: pick the rule (A1.1 / A1.4 / A1.5 / A1.7 from FRM_DB) and the transaction step
   (e.g. "Large credit" or "Debit"). Type and category are filled for you (under "More fields"); mode and channel
   are filled but can be changed. The blue box says what the rule needs in plain words; the hint box shows,
   from the account's current state, the amount needed to alert and whether this transaction will alert.
3. **Result**: a one-line verdict (decision, alerts, summary change), then the steps (request, rules started,
   state before, alerts + evidence, summary diff, timing). FRM_TXN_24H is deliberately not shown in the page. Click a history row to see an older send.

## SQL query tab

- Runs one statement at a time on the same localhost:1521/FRM_DB. Ctrl+Enter runs the selected text, or the whole editor when nothing is selected.
- SELECT / WITH run freely and show at most 1000 rows. Anything else (INSERT, UPDATE, DELETE, DDL, PL/SQL blocks) needs "Allow changes" ticked plus a confirm, and is committed at once.
- Mixed-case table and column names need double quotes, e.g. `select * from "FRM_ACCOUNT_SUMMARY" where "account_Id" = 402`.
- "Save query" stores the name and SQL in `saved-queries.json` next to this README; saving with an existing name asks before replacing it.

## How it works

- Tech: ASP.NET Core (.NET 8) minimal API + one static HTML/JS page. Chosen because the summary
  step must run FRM's existing C# `FrmLiveFunctions.ApplyTransactionToSummaryAsync` unchanged.
- `start.ps1` copies the backend's `Microservices\FRM\Frm` (read-only, without bin/obj/appsettings/logs)
  to `.frm-src\Frm` and the tool builds against that copy, so the backend repo is never written to,
  and the tool always uses the current FRM source.
- Send = read state before -> POST evaluate-transaction -> (checkbox on) run
  `ApplyTransactionToSummaryAsync(transaction, FrmLiveCache.GetLiveRulesAsync(date))` -> read state after
  -> load the new alerts and their FRM_ALERT_GENERATED_FOR_DATA rows.
- Rule routing shown in step 2 comes from FRM's own `Classify` / `SelectRules` / `LiveRuleTable`.
  The "why" text in step 4 is the tool's own reading of the BEFORE row; the outcome (matched / alert / duplicate) is FRM's.
- Resend last = same request and transactionId, summary update always OFF (the updater has no resend guard).
- Reset account state deletes only that account's FRM_ACCOUNT_SUMMARY row and FRM_TXN_24H rows (asks first).
  Alerts and rules are never touched.
- transactionId starts at 900001 (or one above the highest test id already in FRM_TXN_24H / alert evidence).

## Notes

- FRM caches rules for up to 5 minutes; the tool loads rules fresh on each send. After a rule edit, FRM and the
  tool can briefly disagree.
- If evaluate fails, the summary update is skipped so the state does not move ahead of FRM.
- The summary update is FRM's code, which keeps one set of columns per rule family using the smallest
  ThresholdAmount and longest window among active rules.
