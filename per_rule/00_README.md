# FRM live rules: one test seed per rule (Oracle)

Flow per rule:
1. Create + approve the FRM rule in the UI (key, parameters and condition are in the header of each SQL file).
2. Run the SQL file (SQL Developer F5 / sqlplus). It creates customer + account, inserts history, prints PowerShell lines.
3. Run the printed PowerShell line(s). They call `POST /common/frm/live-alerts/evaluate-transaction`. That call raises the alert.

A rule created today is effective tomorrow. To test today, set `v_day := TRUNC(SYSDATE) + 1` in the SQL file.

| File | Rule | Account | Rule key | Parameters | Condition |
|---|---|---|---|---|---|
| 01 | A12.1 | 401 HVT | highValueTransactionLive | none | >= 1000000 |
| 02 | A4.2 | 402 ODH | largeDigitalPaymentAtOddHoursLive | none | >= 50000 |
| 03 | B6.5 | 403 OUT | transactionsOutsideNormalHoursTodayLive | none | >= 3 |
| 04 | A12.4 | 404 RAP | rapidMultipleTransactionsInLastNMinutes | Last N Minutes 10 | >= 5 |
| 05 | A12.5 | 405 MPM | multiplePaymentMethodsInLastNMinutes | Last N Minutes 30 | >= 3 |
| 06 | A14.2 | 406 CRP | rapidMultipleCardPurchasesInLastNMinutes | Last N Minutes 15 | >= 4 |
| 07 | A16.2 | 407 CHQ | largeChequeThenRapidWithdrawalInLastNHours | Large Cheque Amount 200000, Last N Hours 2 | >= 80 |
| 08 | A12.7 | 408 RND | justUnderRoundAmountInLastNHours | Round Limit 50000, Band % 2, Last N Hours 1 | >= 3 |
| 09 | A19.2 | 409 SML | smallCreditsThenLargeWithdrawalInLastNHours | Large Withdrawal 100000, Small Credit Up To 5000, Last N Hours 6 | >= 10 |
| 10 | A2.1 | 410 NAC | newAccountHeavyCreditsInFirstNDays / newAccountHeavyDebitsInFirstNDays | New Account Days 30 | >= 500000 / >= 200000 |
| 11 | A12.8 | 411 NAT | newAccountManyTransactionsInFirstNDays | New Account Days 30 | >= 20 |

Ids: customer = account = account-link id 401-411 (marker FLT). Transactions use a new 100-id block in 9800000-9899999
on every run. Re-running a file resets only that account's rows. Old alerts are kept.
