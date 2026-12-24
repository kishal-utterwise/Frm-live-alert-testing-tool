# Sends the live test transactions for the LVD customers/accounts 101-120 to the FRM live-alert API.
# Run on the day you test (rules must already be effective that day):
#   powershell -ExecutionPolicy Bypass -File D:\CBS\frm_live_rule_test\send_monday_transactions.ps1
# Options: -Date 2026-12-14  -BaseUrl http://localhost:5007  -IdBase 960000  -Only CHQ,RND
# Re-running with the same -IdBase re-sends the same transaction ids, which the alert dedupe ignores:
# use a new -IdBase (e.g. 961000) and a new -Date for a fresh run.
param(
    [string]$Date = (Get-Date).ToString('yyyy-MM-dd'),
    [string]$BaseUrl = 'http://localhost:5007',
    [int]$IdBase = 960000,
    [string[]]$Only = @()
)

# type: Credit 0 / Debit 1. mode: Cash 0, Cheque 1, Neft 4, Rtgs 5, Imps 6, Upi 7, Card 8, $null = none.
# channel: Branch 0, ATM 1, Clearing 3, EChannel 4, POS 6. category: Withdrawal 0, Deposit 1, Transfer 4.
# Columns: code, account/customer id, time, type, mode, channel, category, amount, narration, expected result
$steps = @(
    @('PAN', 101, '11:00', 0, 4, 4, 4, 60000, 'NEFT CR', 'A3.2 month total 2,30,000 and FY total 3,30,000 -> ALERT'),

    @('SH1', 102, '12:00', 1, 7, 4, 4, 2000, 'UPI DR', 'A3.3 mobile shared by 2 UCICs -> ALERT'),

    @('KYC', 104, '12:00', 1, 7, 4, 4, 1000, 'UPI DR', 'A3.1 count 1'),
    @('KYC', 104, '12:20', 1, 7, 4, 4, 1000, 'UPI DR', 'A3.1 count 2'),
    @('KYC', 104, '12:40', 1, 7, 4, 4, 1000, 'UPI DR', 'A3.1 count 3 -> ALERT'),

    @('SPU', 105, '12:30', 1, 7, 4, 4, 12000, 'UPI DR', 'A4.1 12,000 / UPI normal 2,000 = 6x -> ALERT'),

    @('SPD', 106, '12:00', 1, 4, 4, 4, 30000, 'NEFT DR', 'A12.3 30,000 / debit normal 5,000 = 6x -> ALERT'),

    @('SPC', 107, '12:00', 0, 0, 0, 1, 30000, 'BY CASH', 'A15.5 30,000 / cash normal 5,000 = 6x -> ALERT'),

    @('CRD', 108, '12:00', 1, 8, 6, 0, 25000, 'POS PURCHASE', 'A14.3 25,000 / card average 2,000 = 12.5x -> ALERT'),

    @('ODD', 109, '21:00', 1, 6, 4, 4, 60000, 'IMPS DR', 'A4.2 60,000 at 21:00, normal hours 10:00-16:05 -> ALERT'),

    @('OUT', 110, '19:00', 1, 7, 4, 4, 500, 'UPI DR', 'B6.5 odd-hour count 1'),
    @('OUT', 110, '19:40', 1, 7, 4, 4, 500, 'UPI DR', 'B6.5 odd-hour count 2'),
    @('OUT', 110, '20:20', 1, 7, 4, 4, 500, 'UPI DR', 'B6.5 odd-hour count 3 -> ALERT'),

    # The weekend credit 50,000 and debit 2,000 come from the cron's new-account totals.
    @('NEW', 111, '12:00', 0, 4, 4, 4, 120000, 'NEFT CR', 'A2.1 credits 50,000 + 1,20,000 = 1,70,000 -> ALERT (heavy credits); A12.8 count 3'),
    @('NEW', 111, '12:03', 1, 6, 4, 4, 90000, 'IMPS DR', 'A2.1 debits 2,000 + 90,000 = 92,000 -> ALERT (heavy debits); A12.8 count 4'),
    @('NEW', 111, '12:06', 1, 7, 4, 4, 1000, 'UPI DR', 'A12.8 count 5 -> ALERT (many transactions)'),

    @('HV', 112, '12:00', 1, 5, 4, 4, 600000, 'RTGS DR', 'A12.1 6,00,000 -> ALERT'),

    @('LRG', 113, '12:00', 0, 4, 4, 4, 120000, 'NEFT CR', 'A12.2 total 1,20,000'),
    @('LRG', 113, '12:10', 0, 4, 4, 4, 110000, 'NEFT CR', 'A12.2 total 2,30,000'),
    @('LRG', 113, '12:20', 0, 4, 4, 4, 130000, 'NEFT CR', 'A12.2 total 3,60,000 -> ALERT'),

    @('ATM', 114, '12:00', 1, $null, 1, 0, 2000, 'ATM WDL', 'A15.1 count 1'),
    @('ATM', 114, '12:05', 1, $null, 1, 0, 2000, 'ATM WDL', 'A15.1 count 2'),
    @('ATM', 114, '12:10', 1, $null, 1, 0, 2000, 'ATM WDL', 'A15.1 count 3'),
    @('ATM', 114, '12:15', 1, $null, 1, 0, 2000, 'ATM WDL', 'A15.1 count 4 -> ALERT'),

    @('RAP', 115, '12:00', 1, 7, 4, 4, 1000, 'UPI DR', 'A12.4 count 1'),
    @('RAP', 115, '12:01', 1, 7, 4, 4, 1000, 'UPI DR', 'A12.4 count 2'),
    @('RAP', 115, '12:02', 1, 7, 4, 4, 1000, 'UPI DR', 'A12.4 count 3'),
    @('RAP', 115, '12:03', 1, 7, 4, 4, 1000, 'UPI DR', 'A12.4 count 4'),
    @('RAP', 115, '12:04', 1, 7, 4, 4, 1000, 'UPI DR', 'A12.4 count 5'),
    @('RAP', 115, '12:05', 1, 7, 4, 4, 1000, 'UPI DR', 'A12.4 count 6 -> ALERT'),

    @('MPM', 116, '12:00', 1, 0, 0, 0, 1000, 'CASH WDL', 'A12.5 methods 1'),
    @('MPM', 116, '12:03', 1, 7, 4, 4, 1000, 'UPI DR', 'A12.5 methods 2'),
    @('MPM', 116, '12:06', 1, 4, 4, 4, 1000, 'NEFT DR', 'A12.5 methods 3'),
    @('MPM', 116, '12:09', 1, 6, 4, 4, 1000, 'IMPS DR', 'A12.5 methods 4 -> ALERT'),

    @('CRP', 117, '12:00', 1, 8, 6, 0, 1500, 'POS PURCHASE', 'A14.2 count 1'),
    @('CRP', 117, '12:05', 1, 8, 6, 0, 1500, 'POS PURCHASE', 'A14.2 count 2'),
    @('CRP', 117, '12:10', 1, 8, 6, 0, 1500, 'POS PURCHASE', 'A14.2 count 3'),
    @('CRP', 117, '12:15', 1, 8, 6, 0, 1500, 'POS PURCHASE', 'A14.2 count 4 -> ALERT'),

    @('CHQ', 118, '12:00', 0, 1, 3, 1, 200000, 'CHQ DEP', 'A16.2 cheque 2,00,000'),
    @('CHQ', 118, '12:10', 1, 4, 4, 4, 80000, 'NEFT DR', 'A16.2 withdrawn 40%'),
    @('CHQ', 118, '12:20', 1, 0, 0, 0, 70000, 'CASH WDL', 'A16.2 withdrawn 75% -> ALERT'),

    @('RND', 119, '12:00', 1, 4, 4, 4, 49500, 'NEFT DR', 'A12.7 just-under count 1'),
    @('RND', 119, '12:05', 1, 4, 4, 4, 50000, 'NEFT DR', 'A12.7 exactly 50,000 is not counted (no check)'),
    @('RND', 119, '12:10', 1, 4, 4, 4, 49999, 'NEFT DR', 'A12.7 just-under count 2'),
    @('RND', 119, '12:15', 1, 4, 4, 4, 49000, 'NEFT DR', 'A12.7 just-under count 3 -> ALERT'),

    @('SML', 120, '12:00', 0, 7, 4, 4, 500, 'UPI CR', 'A19.2 small credit 1'),
    @('SML', 120, '12:03', 0, 7, 4, 4, 800, 'UPI CR', 'A19.2 small credit 2'),
    @('SML', 120, '12:06', 0, 7, 4, 4, 300, 'UPI CR', 'A19.2 small credit 3'),
    @('SML', 120, '12:10', 1, 4, 4, 4, 40000, 'NEFT DR', 'A19.2 large withdrawal after 3 small credits -> ALERT')
)

$url = "$BaseUrl/common/frm/live-alerts/evaluate-transaction"
# /common only checks that an Authorization header exists.
$headers = @{ Authorization = 'Bearer live-test' }
$id = $IdBase

foreach ($s in $steps) {
    $id++
    if ($Only.Count -gt 0 -and $Only -notcontains $s[0]) { continue }

    $body = [ordered]@{
        transactionId       = $id
        referenceNumber     = "LVD$id"
        account_Id          = $s[1]
        customer_Id         = $s[1]
        branch_Id           = 201
        type                = $s[3]
        modeOfTransaction   = $s[4]
        channel             = $s[5]
        category            = $s[6]
        amount              = $s[7]
        transactionDateTime = "$($Date)T$($s[2]):00"
        valueDateTime       = "$($Date)T$($s[2]):00"
        narration           = "$($s[8]) LVD $($s[0])"
        instrumentNumber    = $(if ($s[0] -eq 'CHQ' -and $s[3] -eq 0) { '000123' } else { $null })
    } | ConvertTo-Json -Compress

    try {
        $resp = Invoke-RestMethod -Method Post -Uri $url -Headers $headers -ContentType 'application/json' -Body $body
        $result = $resp | ConvertTo-Json -Compress -Depth 6
    }
    catch {
        $result = "ERROR: $($_.Exception.Message)"
    }
    Write-Host ("{0,-4} id={1} {2} amt={3,-7} expect: {4}" -f $s[0], $id, $s[2], $s[7], $s[9])
    Write-Host ("      response: {0}" -f $result)
}
