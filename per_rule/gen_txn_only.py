import sys, os

OUT_DIR = sys.argv[1]

BLOCK = r"""
-- Rule key  : {key}
-- Parameters: {params}
-- Condition : {cond}
-- Test data : {who}
-- Expected  : {expect}
-- Cron jobs : {jobs}{extra_note}
SET SERVEROUTPUT ON SIZE UNLIMITED
DECLARE
    v_now    DATE          := SYSDATE;   -- transactions are dated NOW; history that must be on earlier days is N days back, same time
    v_branch NUMBER        := 201;
    v_scheme NUMBER        := 2;
    v_url    VARCHAR2(200) := 'http://localhost:5007/common/frm/live-alerts/evaluate-transaction';
    c_id     CONSTANT NUMBER := {cid};   -- customer id = account id of the customer that transacts
{vars}    v_id     NUMBER;
    v_bad    NUMBER;
    v_ts     DATE;
    v_slot   NUMBER;
    v_n      NUMBER;
    v_sum1   NUMBER;
    v_cnt1   NUMBER;
    v_sum2   NUMBER;
    v_cnt2   NUMBER;
    v_calls  VARCHAR2(32767);

    -- Customer + account + link (id p_id, marker FLT), and removes this customer's earlier test TRANSACTIONS.
    PROCEDURE setup(p_id NUMBER, p_opened VARCHAR2 DEFAULT '2025-01-01', p_pan_type VARCHAR2 DEFAULT NULL,
                    p_kyc VARCHAR2 DEFAULT NULL, p_mobile VARCHAR2 DEFAULT NULL) IS
        v_ucic VARCHAR2(20) := 'FLTC' || TO_CHAR(p_id, 'FM0000');
        v_acno VARCHAR2(20) := 'FLT' || TO_CHAR(p_id, 'FM0000');
    BEGIN
        SELECT COUNT(*) INTO v_bad FROM dual WHERE
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "id" = p_id AND NVL("ucic", ' ') <> v_ucic) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "id" = p_id AND NVL("accountNumber", ' ') <> v_acno) OR
            EXISTS (SELECT 1 FROM "ACCOUNT_CUSTOMER" WHERE "id" = p_id AND (NVL("account_Id", -1) <> p_id OR NVL("customer_Id", -1) <> p_id));
        IF v_bad > 0 THEN
            RAISE_APPLICATION_ERROR(-20001, 'Id ' || p_id || ' belongs to a real customer/account. Change the id. Nothing changed.');
        END IF;

        DELETE FROM "TRANSACTIONS" WHERE "customer_Id" = p_id AND "referenceNumber" LIKE 'FLT%';

        MERGE INTO "CUSTOMER_DETAILS" c USING (SELECT p_id AS id FROM dual) s ON (c."id" = s.id)
        WHEN MATCHED THEN UPDATE SET c."isIndividual" = 1, c."ucic" = v_ucic, c."panType" = p_pan_type, c."panCardNumber" = NULL,
            c."kycStatus" = p_kyc, c."primaryMobileNumber" = p_mobile, c."rekycDueOn" = TIMESTAMP '2030-12-31 00:00:00',
            c."branchId" = v_branch, c."status" = 'APPROVED', c."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "isIndividual", "ucic", "panType", "kycStatus", "primaryMobileNumber", "rekycDueOn",
            "branchId", "status", "createdAt", "isDeleted")
            VALUES (p_id, 1, v_ucic, p_pan_type, p_kyc, p_mobile, TIMESTAMP '2030-12-31 00:00:00', v_branch, 'APPROVED', SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT" a USING (SELECT p_id AS id FROM dual) s ON (a."id" = s.id)
        WHEN MATCHED THEN UPDATE SET a."accountNumber" = v_acno, a."accountCode" = v_acno, a."branch_Id" = v_branch,
            a."scheme_Id" = v_scheme, a."currentStatus" = 0, a."dateOfOpening" = p_opened, a."ucic" = v_ucic, a."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "accountNumber", "accountCode", "branch_Id", "scheme_Id", "currentStatus",
            "dateOfOpening", "ucic", "createdAt", "isDeleted")
            VALUES (p_id, v_acno, v_acno, v_branch, v_scheme, 0, p_opened, v_ucic, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT_CUSTOMER" ac USING (SELECT p_id AS id FROM dual) s ON (ac."id" = s.id)
        WHEN MATCHED THEN UPDATE SET ac."customer_Id" = p_id, ac."account_Id" = p_id, ac."customerAccountRelationshipType" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "account_Id", "customerAccountRelationshipType") VALUES (p_id, p_id, p_id, 0);
    END;

    -- TRANSACTIONS only. A trigger row is also queued as an API call, printed at the end.
    -- type 0 Credit / 1 Debit | mode 0 Cash, 1 Cheque, 4 NEFT, 5 RTGS, 6 IMPS, 7 UPI, 8 Card
    -- channel 0 Branch, 1 ATM, 3 Clearing, 4 EChannel, 6 POS | category 0 Withdrawal, 1 Deposit, 4 Transfer
    PROCEDURE txn(p_at DATE, p_type NUMBER, p_mode NUMBER, p_channel NUMBER, p_category NUMBER, p_amount NUMBER,
                  p_narration VARCHAR2, p_trigger BOOLEAN DEFAULT FALSE) IS
    BEGIN
        INSERT INTO "TRANSACTIONS" ("id", "referenceNumber", "type", "category", "amount", "runningBalance", "status",
            "currency", "transactionDateTime", "valueDateTime", "narration", "channel", "modeOfTransaction",
            "account_Id", "customer_Id", "branch_Id", "isReversed", "isDeleted")
        VALUES (v_id, 'FLT' || v_id, p_type, p_category, p_amount, 0, 'SUCCESS', 'INR', p_at, p_at, p_narration,
            p_channel, p_mode, c_id, c_id, v_branch, 0, 0);

        IF p_trigger THEN
            v_calls := v_calls || 'Invoke-RestMethod -Method Post -Uri ''' || v_url ||
                ''' -Headers @{{Authorization=''Bearer live-test''}} -ContentType ''application/json'' -Body ''' ||
                '{{"transactionId":' || v_id || ',"referenceNumber":"FLT' || v_id || '","account_Id":' || c_id ||
                ',"customer_Id":' || c_id || ',"branch_Id":' || v_branch || ',"type":' || p_type ||
                ',"modeOfTransaction":' || p_mode || ',"channel":' || p_channel || ',"category":' || p_category ||
                ',"amount":' || p_amount ||
                ',"transactionDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"valueDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"narration":"' || p_narration || '"}}'' | ConvertTo-Json -Depth 6' || CHR(10);
        END IF;
        v_id := v_id + 1;
    END;
BEGIN
    -- New ids every run (block of 100 in 9800000-9899999), so the alert duplicate check never blocks a re-run.
    SELECT GREATEST(
             NVL((SELECT MAX("id") FROM "TRANSACTIONS" WHERE "id" BETWEEN 9800000 AND 9899999), 9799999),
             NVL((SELECT MAX("Id") FROM "FRM_TXN_24H" WHERE "Id" BETWEEN 9800000 AND 9899999), 9799999),
             NVL((SELECT MAX("sourceRecordId") FROM "FRM_ALERT_GENERATED_FOR_DATA" WHERE "sourceRecordId" BETWEEN 9800000 AND 9899999), 9799999))
      INTO v_id FROM dual;
    v_id := (TRUNC(v_id / 100) + 1) * 100 + 1;

{body}
    -- Stale FRM_TXN_24H rows from an earlier run of this block would be counted again: run the RESET block first.
    SELECT COUNT(*) INTO v_n FROM "FRM_TXN_24H" WHERE "customer_Id" = c_id;
    COMMIT;

    DBMS_OUTPUT.PUT_LINE('{rule}: TRANSACTIONS written for customer/account ' || c_id || ' at ' || TO_CHAR(v_now, 'YYYY-MM-DD HH24:MI'));
    IF v_n > 0 THEN
        DBMS_OUTPUT.PUT_LINE('WARNING: FRM_TXN_24H already has ' || v_n || ' row(s) for ' || c_id || ' from an earlier run. Run the RESET block, then this block again.');
    END IF;
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 1 - run cron job(s): {jobs}');
    DBMS_OUTPUT.PUT_LINE('STEP 2 - check what the cron built:');
{checks}    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 3 - send the transaction(s) to the live API in PowerShell:');
    DBMS_OUTPUT.PUT_LINE(v_calls);
END;
/
"""

PURGE = 'FrmTxn24hPurgeJob'
CUST = 'FrmCustomerSummaryJob'
ACCT = 'FrmAccountSummaryJob'

def h(minutes_ago, ty, mo, ch, ca, amt, nar):
    # Today's rows are dated exactly now. Rows that must be on an earlier day keep the current time, N days back.
    days = minutes_ago // 1440
    at = 'v_now' if days == 0 else f'v_now - {days}'
    return f"    txn({at}, {ty}, {mo}, {ch}, {ca}, {amt}, '{nar}');\n"

def t(ty, mo, ch, ca, amt, nar):
    return f"    txn(v_now, {ty}, {mo}, {ch}, {ca}, {amt}, '{nar}', TRUE);\n"

def put(s):
    return f"    DBMS_OUTPUT.PUT_LINE({s});\n"

def q(sql):
    # sql text inside a PL/SQL string literal
    return sql.replace("'", "''")

def check_24h():
    return (put("'  SELECT COUNT(*) FROM \"FRM_TXN_24H\" WHERE \"account_Id\" = ' || c_id || ';'") +
            "    SELECT COUNT(*) INTO v_cnt1 FROM \"TRANSACTIONS\" WHERE \"account_Id\" = c_id AND \"referenceNumber\" LIKE 'FLT%' AND \"transactionDateTime\" > v_now - 1;\n" +
            put("'    expected about ' || v_cnt1 || ' (rows of the last 24h, incl. the trigger: the purge job copies it too; the API then skips it)'"))

def check_sql(sql, expected):
    return put("'  " + q(sql) + "'") + put("'    expected ' || " + expected)

NORMAL_HOURS = r"""    -- Normal hours history: 10 past days, one credit a day in the 5-minute slot 4 hours from now. The job's 10th-90th
    -- percentile then gives exactly that slot, so the current time is outside normal hours.
    v_slot := TRUNC(((v_now + 4/24) - TRUNC(v_now + 4/24)) * 288 + 0.000001);
    FOR k IN 1 .. 10 LOOP
        v_ts := TRUNC(v_now) - k + NUMTODSINTERVAL(v_slot * 5, 'MINUTE');
        txn(v_ts, 0, 4, 4, 4, 5000, 'NEFT CR FLT');
    END LOOP;
"""

NORMAL_HOURS_CHECK = (put("'  SELECT \"normalTxnStartTime\", \"normalTxnEndTime\" FROM \"FRM_CUSTOMER_SUMMARY\" WHERE \"customer_Id\" = ' || c_id || ';'") +
    put("'    expected ' || TO_CHAR(TRUNC(v_now) + NUMTODSINTERVAL(v_slot * 5, 'MINUTE'), 'HH24:MI:SS') || ' / ' || "
        "TO_CHAR(TRUNC(v_now) + NUMTODSINTERVAL(v_slot * 5 + 4, 'MINUTE') + NUMTODSINTERVAL(59, 'SECOND'), 'HH24:MI:SS')"))

def past_days(ty, mo, ch, ca, amt, nar):
    return (f"    FOR k IN 1 .. 10 LOOP\n"
            f"        v_ts := v_now - k;\n"
            f"        txn(v_ts, {ty}, {mo}, {ch}, {ca}, {amt}, '{nar}');\n"
            f"    END LOOP;\n")

def early(minutes):
    return ''

D = 1440

# ---------------------------------------------------------------- file 1: 11 live rules
rules1 = []
rules1.append(dict(rule='A12.1 High-value transaction', key='highValueTransactionLive', params='none', cond='>= 1000000',
    cid=401, who='account 401 (FLT0401)', expect='RTGS debit 12,00,000 now -> 1 alert', jobs='none',
    body="    setup(c_id);\n", checks=put("'  nothing to check: the rule reads only the incoming transaction'"),
    triggers=t(1, 5, 4, 4, 1200000, 'RTGS DR FLT HVT')))

rules1.append(dict(rule='A4.2 Large digital payment at odd hours', key='largeDigitalPaymentAtOddHoursLive', params='none', cond='>= 50000',
    cid=402, who='account 402 (FLT0402)', expect='normal hours = a 5-min slot 4h from now; UPI debit 60,000 now is outside -> 1 alert',
    jobs=f'{CUST} (normal hours step; needs the RESET block if it already ran today)',
    body="    setup(c_id);\n" + NORMAL_HOURS, checks=NORMAL_HOURS_CHECK,
    triggers=t(1, 7, 4, 4, 60000, 'UPI DR FLT ODH')))

rules1.append(dict(rule='B6.5 Transactions outside normal hours', key='transactionsOutsideNormalHoursTodayLive', params='none', cond='>= 3',
    cid=403, who='account 403 (FLT0403)', expect='3 odd-hour transactions today (all now) -> count 3 -> 1 alert',
    jobs=f'{CUST} (normal hours; RESET first if it already ran today), then {PURGE}', extra_note=early(10),
    body="    setup(c_id);\n" + NORMAL_HOURS + h(10, 1, 7, 4, 4, 500, 'UPI DR FLT OUT') + h(5, 1, 7, 4, 4, 500, 'UPI DR FLT OUT'),
    checks=NORMAL_HOURS_CHECK + check_24h(), triggers=t(1, 7, 4, 4, 500, 'UPI DR FLT OUT')))

rules1.append(dict(rule='A12.4 Rapid multiple transactions', key='rapidMultipleTransactionsInLastNMinutes', params='Last N Minutes = 10', cond='>= 5',
    cid=404, who='account 404 (FLT0404)', expect='4 transactions now + the trigger now = 5 in the window -> 1 alert', jobs=PURGE,
    body="    setup(c_id);\n" + h(8, 1, 7, 4, 4, 1000, 'UPI DR FLT RAP') + h(6, 0, 7, 4, 4, 1000, 'UPI CR FLT RAP') +
         h(4, 1, 7, 4, 4, 1000, 'UPI DR FLT RAP') + h(2, 1, 7, 4, 4, 1000, 'UPI DR FLT RAP'),
    checks=check_24h(), triggers=t(1, 7, 4, 4, 1000, 'UPI DR FLT RAP')))

rules1.append(dict(rule='A12.5 Multiple payment methods', key='multiplePaymentMethodsInLastNMinutes', params='Last N Minutes = 30', cond='>= 3',
    cid=405, who='account 405 (FLT0405)', expect='debit modes Cash, UPI, NEFT (trigger), all now = 3 -> 1 alert', jobs=PURGE,
    body="    setup(c_id);\n" + h(15, 1, 0, 0, 0, 2000, 'CASH WDL FLT MPM') + h(12, 0, 6, 4, 4, 9000, 'IMPS CR FLT MPM') + h(8, 1, 7, 4, 4, 2000, 'UPI DR FLT MPM'),
    checks=check_24h(), triggers=t(1, 4, 4, 4, 2000, 'NEFT DR FLT MPM')))

rules1.append(dict(rule='A14.2 Rapid multiple card purchases', key='rapidMultipleCardPurchasesInLastNMinutes', params='Last N Minutes = 15', cond='>= 4',
    cid=406, who='account 406 (FLT0406)', expect='3 POS purchases + the trigger, all now = 4 (ATM card withdrawal not counted) -> 1 alert', jobs=PURGE,
    body="    setup(c_id);\n" + h(12, 1, 8, 1, 0, 2000, 'ATM WDL FLT CRP') + h(9, 1, 8, 6, 0, 1500, 'POS PURCHASE FLT CRP') +
         h(6, 1, 8, 6, 0, 1500, 'POS PURCHASE FLT CRP') + h(3, 1, 8, 6, 0, 1500, 'POS PURCHASE FLT CRP'),
    checks=check_24h(), triggers=t(1, 8, 6, 0, 1500, 'POS PURCHASE FLT CRP')))

rules1.append(dict(rule='A16.2 Large cheque deposit then rapid withdrawal', key='largeChequeThenRapidWithdrawalInLastNHours',
    params='Large Cheque Amount (ThresholdAmount) = 200000, Last N Hours = 2', cond='>= 80',
    cid=407, who='account 407 (FLT0407)', expect='cheque 3,00,000, NEFT 1,50,000, cash 1,00,000 trigger, all now = 83.33% -> 1 alert', jobs=PURGE,
    body="    setup(c_id);\n" + h(75, 0, 1, 3, 1, 300000, 'CHQ DEP FLT CHQ') + h(45, 1, 4, 4, 4, 150000, 'NEFT DR FLT CHQ'),
    checks=check_24h(), triggers=t(1, 0, 0, 0, 100000, 'CASH WDL FLT CHQ')))

rules1.append(dict(rule='A12.7 Irregular round amounts', key='justUnderRoundAmountInLastNHours',
    params='Round Limit (ThresholdAmount) = 50000, Band % Below the Limit (TolerancePercentage) = 2, Last N Hours = 1', cond='>= 3',
    cid=408, who='account 408 (FLT0408)', expect='49,500 + 49,999 + 49,000 trigger, all now = 3 (48,000 and 50,000 not counted) -> 1 alert', jobs=PURGE,
    body="    setup(c_id);\n" + h(40, 1, 4, 4, 4, 48000, 'NEFT DR FLT RND') + h(30, 1, 4, 4, 4, 49500, 'NEFT DR FLT RND') +
         h(20, 1, 4, 4, 4, 50000, 'NEFT DR FLT RND') + h(10, 1, 4, 4, 4, 49999, 'NEFT DR FLT RND'),
    checks=check_24h(), triggers=t(1, 4, 4, 4, 49000, 'NEFT DR FLT RND')))

smalls = [2000, 3500, 5000, 2500, 4000, 3000, 4500, 2200, 4800, 3300]
rules1.append(dict(rule='A19.2 Small transactions then large withdrawal', key='smallCreditsThenLargeWithdrawalInLastNHours',
    params='Large Withdrawal Amount (ThresholdAmount) = 100000, Small Credit Up To (SmallAmount) = 5000, Last N Hours = 6', cond='>= 10',
    cid=409, who='account 409 (FLT0409)', expect='10 small credits now, then 1,20,000 debit trigger now -> 1 alert', jobs=PURGE,
    body="    setup(c_id);\n" + "".join(h(270 - 20 * i, 0, 7, 4, 4, a, 'UPI CR FLT SML') for i, a in enumerate(smalls)) +
         h(60, 0, 7, 4, 4, 6000, 'UPI CR FLT SML'),
    checks=check_24h(), triggers=t(1, 4, 4, 4, 120000, 'NEFT DR FLT SML')))

NEWACCT_CHECK = (put("'  SELECT \"newAcctCreditSum\", \"newAcctCreditCount\", \"newAcctDebitSum\", \"newAcctDebitCount\", \"newAcctFirstTxnId\" FROM \"FRM_ACCOUNT_SUMMARY\" WHERE \"account_Id\" = ' || c_id || ';'"))
rules1.append(dict(rule='A2.1 New account heavy use (credits + debits)',
    key='newAccountHeavyCreditsInFirstNDays and newAccountHeavyDebitsInFirstNDays (2 rules)',
    params='New Account Days (LastNDays) = 30', cond='credits >= 500000, debits >= 200000',
    cid=410, who='account 410 (FLT0410), opened 5 days ago; credit 4 days ago, debit 3 days ago, rest now',
    expect='credits 1,00,000 + 20,000 + 4,00,000 = 5,20,000 -> alert; debits 30,000 + 1,80,000 = 2,10,000 -> alert',
    jobs=f'{ACCT} (a new-account rule must be active today; RESET first if it already ran today), then {PURGE}', extra_note=early(10),
    vars="    v_first  NUMBER;\n",
    body="    setup(c_id, p_opened => TO_CHAR(TRUNC(v_now) - 5, 'YYYY-MM-DD'));\n    v_first := v_id;\n" +
         h(4 * D, 0, 4, 4, 4, 100000, 'NEFT CR FLT NAC') + h(3 * D, 1, 6, 4, 4, 30000, 'IMPS DR FLT NAC') + h(10, 0, 7, 4, 4, 20000, 'UPI CR FLT NAC'),
    checks=NEWACCT_CHECK + put("'    expected 100000, 1, 30000, 1, ' || v_first") + check_24h(),
    triggers=t(0, 4, 4, 4, 400000, 'NEFT CR FLT NAC') + t(1, 5, 4, 4, 180000, 'RTGS DR FLT NAC')))

past = [(300, 0, 10000), (270, 1, 5000), (240, 0, 10000), (180, 1, 5000), (120, 0, 10000), (60, 1, 5000)]
today = [(35, 0, 3000), (30, 1, 1000), (25, 0, 3000), (20, 1, 1000), (15, 0, 3000), (10, 1, 1000), (5, 0, 3000)]
rules1.append(dict(rule='A12.8 New account unusual pattern', key='newAccountManyTransactionsInFirstNDays',
    params='New Account Days (LastNDays) = 30', cond='>= 20',
    cid=411, who='account 411 (FLT0411), opened 3 days ago; 6 transactions 2 days ago, 6 yesterday, 7 + trigger now', expect='12 before today + 7 today + this one = 20 -> 1 alert',
    jobs=f'{ACCT} (a new-account rule must be active today; RESET first if it already ran today), then {PURGE}', extra_note=early(35),
    vars="    v_first  NUMBER;\n",
    body="    setup(c_id, p_opened => TO_CHAR(TRUNC(v_now) - 3, 'YYYY-MM-DD'));\n    v_first := v_id;\n" +
         "".join(h(2 * D + m, ty, 7, 4, 4, a, f"UPI {'CR' if ty == 0 else 'DR'} FLT NAT") for m, ty, a in past) +
         "".join(h(D + m, ty, 7, 4, 4, a, f"UPI {'CR' if ty == 0 else 'DR'} FLT NAT") for m, ty, a in past) +
         "".join(h(m, ty, 7, 4, 4, a, f"UPI {'CR' if ty == 0 else 'DR'} FLT NAT") for m, ty, a in today),
    checks=NEWACCT_CHECK + put("'    expected 60000, 6, 30000, 6, ' || v_first") + check_24h(),
    triggers=t(1, 7, 4, 4, 1000, 'UPI DR FLT NAT')))

# ---------------------------------------------------------------- file 2: customer summary rules
NORMALS_CHECK = put("'  SELECT \"avgDailyDebitAmount\", \"upiAvgDailyDebitAmount\", \"cashAvgDailyCreditAmount\", \"cardAvgPurchaseAmount\" FROM \"FRM_CUSTOMER_SUMMARY\" WHERE \"customer_Id\" = ' || c_id || ';'")
NORMALS_JOBS = f'{CUST} (normals step; RESET first if it already ran today)'

def check_24h_cust():
    return (put("'  SELECT COUNT(*) FROM \"FRM_TXN_24H\" WHERE \"customer_Id\" = ' || c_id || ';'") +
            "    SELECT COUNT(*) INTO v_cnt1 FROM \"TRANSACTIONS\" WHERE \"customer_Id\" = c_id AND \"referenceNumber\" LIKE 'FLT%' AND \"transactionDateTime\" > v_now - 1;\n" +
            put("'    expected about ' || v_cnt1 || ' (rows of the last 24h, incl. the trigger)'"))

rules2 = []
rules2.append(dict(rule='A3.2 No PAN, high credits', cid=412,
    key='panMissingCreditsSumThisMonth (month) and/or panMissingCreditsSumThisFinancialYear (FY)',
    params='none', cond='>= 300000 (month rule) / >= 300000 (FY rule)',
    who='customer 412 (FLT0412), panType = PAN with no PAN number; credits 40 and 5 days ago, rest now',
    expect='credits before today + today 2,00,000 + trigger 1,50,000 >= 3,50,000 -> 1 alert per rule (every further credit alerts again)',
    jobs=f'{CUST} (PAN step, full rebuild every run), then {PURGE}', extra_note=early(10),
    body="    setup(c_id, p_pan_type => 'PAN');\n" +
         h(40 * D, 0, 4, 4, 4, 50000, 'NEFT CR FLT PAN') + h(5 * D, 0, 4, 4, 4, 50000, 'NEFT CR FLT PAN') + h(10, 0, 4, 4, 4, 200000, 'NEFT CR FLT PAN') +
         "    -- Expected totals before today (month = 1st of this month, FY = 1 April), read back from TRANSACTIONS.\n"
         "    SELECT NVL(SUM(CASE WHEN \"transactionDateTime\" >= TRUNC(v_now, 'MM') THEN \"amount\" END), 0),\n"
         "           COUNT(CASE WHEN \"transactionDateTime\" >= TRUNC(v_now, 'MM') THEN 1 END), NVL(SUM(\"amount\"), 0), COUNT(*)\n"
         "      INTO v_sum1, v_cnt1, v_sum2, v_cnt2\n"
         "      FROM \"TRANSACTIONS\"\n"
         "     WHERE \"customer_Id\" = c_id AND \"type\" = 0 AND \"referenceNumber\" LIKE 'FLT%'\n"
         "       AND \"transactionDateTime\" >= ADD_MONTHS(TRUNC(ADD_MONTHS(v_now, -3), 'YYYY'), 3) AND \"transactionDateTime\" < TRUNC(v_now);\n",
    checks=put("'  SELECT \"panMissing\", \"creditSumThisMonthWhilePanMissing\", \"creditCountThisMonthWhilePanMissing\", \"creditSumThisFyWhilePanMissing\", \"creditCountThisFyWhilePanMissing\" FROM \"FRM_CUSTOMER_SUMMARY\" WHERE \"customer_Id\" = ' || c_id || ';'") +
           put("'    expected 1, ' || v_sum1 || ', ' || v_cnt1 || ', ' || v_sum2 || ', ' || v_cnt2 || '  -> live month total ' || (v_sum1 + 350000) || ', FY total ' || (v_sum2 + 350000)") +
           check_24h_cust(),
    triggers=t(0, 4, 4, 4, 150000, 'NEFT CR FLT PAN')))

rules2.append(dict(rule='A4.1 UPI debits spike vs daily normal', cid=413, key='upiDebitsTodayTimesDailyAverage',
    params='ThresholdAmount (minimum today total) = 5000', cond='>= 3', who='customer 413 (FLT0413), UPI debit 2,000 on each of the 10 days before today (current time), rest now',
    expect='today UPI 4,000 + trigger 8,000 = 12,000 / 2,000 = 6 -> 1 alert (once per customer per day)',
    jobs=NORMALS_JOBS + f', then {PURGE}', extra_note=early(10),
    body="    setup(c_id);\n" + past_days(1, 7, 4, 4, 2000, 'UPI DR FLT SPU') + h(5, 1, 7, 4, 4, 4000, 'UPI DR FLT SPU'),
    checks=NORMALS_CHECK + put("'    expected 2000, 2000, null, null'") + check_24h_cust(),
    triggers=t(1, 7, 4, 4, 8000, 'UPI DR FLT SPU')))

rules2.append(dict(rule='A12.3 All debits spike vs daily normal', cid=414, key='debitsTodayTimesDailyAverage',
    params='ThresholdAmount (minimum today total) = 10000', cond='>= 3', who='customer 414 (FLT0414), NEFT debit 5,000 on each of the 10 days before today (current time), rest now',
    expect='today IMPS 10,000 + trigger NEFT 20,000 = 30,000 / 5,000 = 6 -> 1 alert (once per customer per day)',
    jobs=NORMALS_JOBS + f', then {PURGE}', extra_note=early(10),
    body="    setup(c_id);\n" + past_days(1, 4, 4, 4, 5000, 'NEFT DR FLT SPD') + h(5, 1, 6, 4, 4, 10000, 'IMPS DR FLT SPD'),
    checks=NORMALS_CHECK + put("'    expected 5000, null, null, null'") + check_24h_cust(),
    triggers=t(1, 4, 4, 4, 20000, 'NEFT DR FLT SPD')))

rules2.append(dict(rule='A15.5 Cash deposits spike vs daily normal', cid=415, key='cashDepositsTodayTimesDailyAverage',
    params='ThresholdAmount (minimum today total) = 10000', cond='>= 3', who='customer 415 (FLT0415), cash deposit 5,000 on each of the 10 days before today (current time), rest now',
    expect='today cash 10,000 + trigger cash 20,000 = 30,000 / 5,000 = 6 -> 1 alert (once per customer per day)',
    jobs=NORMALS_JOBS + f', then {PURGE}', extra_note=early(10),
    body="    setup(c_id);\n" + past_days(0, 0, 0, 1, 5000, 'BY CASH FLT SPC') + h(5, 0, 0, 0, 1, 10000, 'BY CASH FLT SPC'),
    checks=NORMALS_CHECK + put("'    expected null, null, 5000, null'") + check_24h_cust(),
    triggers=t(0, 0, 0, 1, 20000, 'BY CASH FLT SPC')))

rules2.append(dict(rule='A14.3 Large card purchase vs average purchase', cid=416, key='cardPurchaseTimesAveragePurchase',
    params='ThresholdAmount (minimum purchase amount) = 10000', cond='>= 5', who='customer 416 (FLT0416), POS purchase 2,000 on each of the 10 days before today (current time)',
    expect='POS purchase 25,000 / 2,000 = 12.5 -> 1 alert (every qualifying purchase alerts)', jobs=NORMALS_JOBS,
    body="    setup(c_id);\n" + past_days(1, 8, 6, 0, 2000, 'POS PURCHASE FLT CRD'),
    checks=NORMALS_CHECK + put("'    expected 2000, null, null, 2000'"),
    triggers=t(1, 8, 6, 0, 25000, 'POS PURCHASE FLT CRD')))

rules2.append(dict(rule='A3.3 Shared mobile / PAN / Aadhaar', cid=417, key='sharedIdentityDistinctUcicCount',
    params='ThresholdAmount (minimum transaction amount) = 1000', cond='>= 2',
    who='customers 417-421 (FLT0417..); v_holders of them get mobile 9812345670; 417 transacts',
    expect='mobile shared by v_holders distinct UCICs (default 2) -> 1 alert',
    jobs=f'{CUST} (shared identity step, full rebuild every run)',
    extra_note='\n-- Re-run    : this rule alerts again only when the count GROWS. For a second test raise v_holders (max 5).'
               '\n-- Note      : the job counts every customer with this mobile, so a real customer using 9812345670 raises the count.',
    vars="    v_holders NUMBER := 2;   -- customers sharing the mobile, 2..5 (ids 417 .. 416 + v_holders)\n",
    body="    IF v_holders NOT BETWEEN 2 AND 5 THEN\n"
         "        RAISE_APPLICATION_ERROR(-20003, 'v_holders must be 2..5. Nothing changed.');\n"
         "    END IF;\n"
         "    FOR i IN 0 .. 4 LOOP\n"
         "        setup(417 + i, p_mobile => CASE WHEN i < v_holders THEN '9812345670' END);\n"
         "    END LOOP;\n",
    checks=put("'  SELECT \"customer_Id\", \"sharedMobileUcicCount\", \"sharedIdentityCustomers\" FROM \"FRM_CUSTOMER_SUMMARY\" WHERE \"customer_Id\" BETWEEN 417 AND 421;'") +
           put("'    expected sharedMobileUcicCount = ' || v_holders || ' for 417 .. ' || (416 + v_holders) || ', others null'"),
    triggers=t(1, 7, 4, 4, 2000, 'UPI DR FLT SHR')))

rules2.append(dict(rule='A3.1 Activity on incomplete KYC', cid=425,
    key='kycBadTransactionsCountToday (count) and/or kycBadTransactionsSumToday (amount)',
    params='none', cond='count >= 3 / amount >= 10000', who='customer 425 (FLT0425), kycStatus = PENDING',
    expect='today credit 5,000 + debit 3,000 + trigger 2,000 = 3 txns, Rs 10,000 -> 1 alert per rule (once per customer per day)',
    jobs=f'{CUST} (KYC step, full rebuild every run), then {PURGE}', extra_note=early(20),
    body="    setup(c_id, p_kyc => 'PENDING');\n" + h(20, 0, 4, 4, 4, 5000, 'NEFT CR FLT KYC') + h(10, 1, 7, 4, 4, 3000, 'UPI DR FLT KYC'),
    checks=put("'  SELECT \"kycBad\" FROM \"FRM_CUSTOMER_SUMMARY\" WHERE \"customer_Id\" = ' || c_id || ';'") + put("'    expected 1'") + check_24h_cust(),
    triggers=t(1, 7, 4, 4, 2000, 'UPI DR FLT KYC')))

RESET = r"""
======================================================================================================================
-- RESET (run only when needed; this is the ONLY block that touches tables other than TRANSACTIONS and master data)
======================================================================================================================
-- Needed when:
--   a) you re-run a rule block within 24 hours: the earlier run's FRM_TXN_24H rows are still there and would be
--      counted again (each rule block prints a WARNING when it finds them), or
--   b) FrmCustomerSummaryJob / FrmAccountSummaryJob already ran today. Their normals, normal-hours and new-account steps
--      are incremental: they read only from their last checkpoint in FRM_JOB_STATE up to today's midnight. A second
--      run the same day does nothing, and back-dated rows (the 10 past days inserted here) are never picked up.
--      Deleting the checkpoint makes the next run a full rebuild from all history.
-- WARNING: a full rebuild reads ALL customers' / accounts' TRANSACTIONS. Fine on a local DB; plan it on a big one.
-- The PAN, shared-identity and KYC steps rebuild fully every run and need no reset.
DELETE FROM "FRM_TXN_24H" WHERE "account_Id" BETWEEN 401 AND 425 OR "customer_Id" BETWEEN 401 AND 425;
DELETE FROM "FRM_JOB_STATE" WHERE "jobName" IN ('FrmCustomerSummaryJob.Normals', 'FrmCustomerSummaryJob.NormalHours',
                                                'FrmAccountSummaryJob.NewAccountTotals');
COMMIT;
"""

def head(title, rules_line, ids):
    return f"""{title}
{'=' * len(title)}

{rules_line}

WHAT THE RULE BLOCKS CHANGE: only TRANSACTIONS, plus the test customer/account master data the transactions need
(CUSTOMER_DETAILS, ACCOUNT, ACCOUNT_CUSTOMER; ids {ids}, marker FLT). They never write FRM_TXN_24H, FRM_CUSTOMER_SUMMARY,
FRM_ACCOUNT_SUMMARY or FRM_JOB_STATE: the cron jobs build those. Each block deletes only its own earlier test TRANSACTIONS.

DATES: every transaction is dated the CURRENT date and time (SYSDATE, DB server clock, expected IST). Only history that
the rule needs on EARLIER days (10-day normals, normal hours, new-account days before today, older PAN credits) is dated
N days back at the same time of day: the cron jobs count only rows before today, so those rows cannot be today.
Normal hours (A4.2 / B6.5) are the one exception to "same time": their 10 past rows sit in the 5-minute slot 4 hours
from now, so that the current time falls OUTSIDE normal hours.

ORDER FOR ONE RULE
  0. The FRM rule must already be ACTIVE and EFFECTIVE TODAY. A rule created today is effective only from tomorrow,
     so create it a day before you test. (FrmAccountSummaryJob also reads today's active rules for New Account Days.)
  1. If needed, run the RESET block below (see when).
  2. Run the rule block in SQL Developer as a script (F5), with DBMS Output on (View > Dbms Output).
  3. Run the cron job(s) the block names, in that order, on the SAME day (the jobs count only rows before today):
       FrmCustomerSummaryJob  normally 01:30 IST - builds FRM_CUSTOMER_SUMMARY from TRANSACTIONS before today
       FrmAccountSummaryJob   normally 01:45 IST - builds FRM_ACCOUNT_SUMMARY new-account totals before today
       FrmTxn24hPurgeJob      normally hourly at :05 - copies the last 24h of TRANSACTIONS into FRM_TXN_24H
     There is no HTTP endpoint to start them: they run on their Quartz schedule (BackGroundJobSetup.cs). To run one
     now, start it the way you normally do locally (e.g. change its cron expression temporarily, or call it from a harness).
  4. Run the printed check query (STEP 2) and compare with the expected value.
  5. Run the printed Invoke-RestMethod line(s) (STEP 3) in PowerShell. Only this API call raises the alert.

Re-running a block gives new transaction ids, so the alert duplicate check never blocks it. Old alerts are kept.
"""

def render(path, title, rules_line, ids, rules):
    with open(path, 'w', encoding='utf-8', newline='\r\n') as f:
        f.write(head(title, rules_line, ids))
        f.write(RESET)
        for i, r in enumerate(rules, 1):
            f.write('\n\n' + '=' * 118 + f"\n-- {i}. {r['rule']}\n" + '=' * 118)
            f.write(BLOCK.format(key=r['key'], params=r['params'], cond=r['cond'], who=r['who'], expect=r['expect'],
                                 jobs=r['jobs'], extra_note=r.get('extra_note', ''), cid=r['cid'], vars=r.get('vars', ''),
                                 body=r['body'] + r['triggers'], checks=r['checks'], rule=r['rule'].split(' ')[0]))

render(os.path.join(OUT_DIR, 'FRM_ALL_LIVE_RULES_TEST_QUERIES.txt'), 'FRM LIVE RULES - ALL TEST QUERIES (Oracle, FRM schema)',
       'Rules (18): A12.1, A4.2, B6.5, A12.4, A12.5, A14.2, A16.2, A12.7, A19.2, A2.1, A12.8, '
       'A3.2, A4.1, A12.3, A15.5, A14.3, A3.3, A3.1.\n'
       'Entity: account id for the first 11, customer id for the last 7 (customer = account id in this test data).\n\n'
       'HOW TO RUN A BLOCK: SQL Developer, paste the block, press F5 (Run Script). Ctrl+Enter sends the "/" line to Oracle\n'
       'and fails with PLS-00103. In other tools run from DECLARE to END; without the "/" and turn DBMS output on.',
       '401-425', rules1 + rules2)
print('ok')
