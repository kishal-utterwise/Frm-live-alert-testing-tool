-- Re-creates the LVD live-rule test data (customers/accounts 101-120) for TODAY, so send_monday_transactions.ps1
-- raises the same 22 alerts (rules 21-42) again. Oracle, FRM schema. Run in SQL Developer (F5) or sqlplus.
--
-- What it does, in one transaction:
--   1. Refuses to run if ids 101-120 belong to anything other than the LVD test customers.
--   2. Deletes the old LVD seed transactions (referenceNumber LVDH...), FRM_TXN_24H rows of 101-120 (yesterday's/earlier
--      API runs would double the counts) and the FRM_CUSTOMER_SUMMARY / FRM_ACCOUNT_SUMMARY rows of 101-120.
--   3. Upserts CUSTOMER_DETAILS, ACCOUNT, ACCOUNT_CUSTOMER for 101-120 (account 111 opened 4 days ago).
--   4. Inserts 159 history transactions dated relative to today (new ids each run, so the alert dedupe never blocks).
--   5. Writes the summary rows the nightly jobs would build, so alerts work today without waiting for 01:30.
--   6. Prints the -IdBase to pass to send_monday_transactions.ps1.
-- Old alerts are kept. Rules 21-42 are NOT created here; the script only checks they exist.

SET SERVEROUTPUT ON

DECLARE
    d        DATE := TRUNC(SYSDATE);
    v_id     NUMBER;
    v_first  NUMBER;
    v_newcr  NUMBER;
    v_bad    NUMBER;
    v_rules  NUMBER;
    v_send   NUMBER;
    s_pan    VARCHAR2(4000);
    s_new    VARCHAR2(4000);
    s_13     VARCHAR2(4000);
    s_11     VARCHAR2(4000);
    TYPE t_codes IS TABLE OF VARCHAR2(3) INDEX BY PLS_INTEGER;
    codes    t_codes;

    -- type: 0 Credit, 1 Debit | mode: 0 Cash, 4 NEFT, 7 UPI, 8 Card | channel: 0 Branch, 4 EChannel, 6 POS
    -- category: 0 Withdrawal, 1 Deposit, 4 Transfer
    PROCEDURE txn(p_cust NUMBER, p_at DATE, p_type NUMBER, p_mode NUMBER, p_channel NUMBER, p_category NUMBER,
                  p_amount NUMBER, p_narration VARCHAR2) IS
    BEGIN
        INSERT INTO "TRANSACTIONS" ("id", "referenceNumber", "type", "category", "amount", "runningBalance", "status",
            "currency", "transactionDateTime", "valueDateTime", "narration", "channel", "modeOfTransaction",
            "account_Id", "customer_Id", "branch_Id", "isReversed", "isDeleted")
        VALUES (v_id, 'LVDH' || v_id, p_type, p_category, p_amount, 0, 'SUCCESS',
            'INR', p_at, p_at, p_narration, p_channel, p_mode,
            p_cust, p_cust, 201, 0, 0);
        v_id := v_id + 1;
    END;

    -- 5-minute slot counts as the normal-hours job stores them: empty slots are blank, slot 120 = 10:00, 192 = 16:00.
    FUNCTION slots(p_a NUMBER, p_a_count NUMBER, p_b NUMBER DEFAULT NULL, p_b_count NUMBER DEFAULT NULL) RETURN VARCHAR2 IS
    BEGIN
        RETURN RPAD(',', p_a, ',') || p_a_count ||
               CASE WHEN p_b IS NOT NULL THEN RPAD(',', p_b - p_a, ',') || p_b_count END;
    END;

    -- Same pattern every day at 10:00 and 16:00, so normal hours = 10:00-16:04:59 for 105-110.
    PROCEDURE daily(p_day DATE, p_with_card BOOLEAN) IS
    BEGIN
        txn(105, p_day + 10/24, 1, 7, 4, 4, 2000, 'UPI DR LVD SPU');
        txn(105, p_day + 16/24, 1, 0, 0, 0, 8000, 'CASH WDL LVD SPU');
        txn(106, p_day + 10/24, 1, 4, 4, 4, 5000, 'NEFT DR LVD SPD');
        txn(106, p_day + 16/24, 0, 4, 4, 4, 5000, 'NEFT CR LVD SPD');
        txn(107, p_day + 10/24, 0, 0, 0, 1, 5000, 'BY CASH LVD SPC');
        txn(107, p_day + 16/24, 0, 4, 4, 4, 1000, 'NEFT CR LVD SPC');
        IF p_with_card THEN
            txn(108, p_day + 10/24, 1, 8, 6, 0, 2000, 'POS LVD CRD');
            txn(108, p_day + 16/24, 1, 4, 4, 4, 10000, 'NEFT DR LVD CRD');
        END IF;
        txn(109, p_day + 10/24, 0, 4, 4, 4, 3000, 'NEFT CR LVD ODD');
        txn(109, p_day + 16/24, 0, 4, 4, 4, 3000, 'NEFT CR LVD ODD');
        txn(110, p_day + 10/24, 0, 4, 4, 4, 3000, 'NEFT CR LVD OUT');
        txn(110, p_day + 16/24, 0, 4, 4, 4, 3000, 'NEFT CR LVD OUT');
    END;
BEGIN
    codes(101) := 'PAN'; codes(102) := 'SH1'; codes(103) := 'SH2'; codes(104) := 'KYC'; codes(105) := 'SPU';
    codes(106) := 'SPD'; codes(107) := 'SPC'; codes(108) := 'CRD'; codes(109) := 'ODD'; codes(110) := 'OUT';
    codes(111) := 'NEW'; codes(112) := 'HV';  codes(113) := 'LRG'; codes(114) := 'ATM'; codes(115) := 'RAP';
    codes(116) := 'MPM'; codes(117) := 'CRP'; codes(118) := 'CHQ'; codes(119) := 'RND'; codes(120) := 'SML';

    -- 1. Safety: ids 101-120 must be free or already LVD test rows.
    SELECT COUNT(*) INTO v_bad FROM "CUSTOMER_DETAILS"
     WHERE "id" BETWEEN 101 AND 120 AND NVL("ucic", ' ') NOT LIKE 'LVDC%';
    IF v_bad = 0 THEN
        SELECT COUNT(*) INTO v_bad FROM "ACCOUNT"
         WHERE "id" BETWEEN 101 AND 120 AND NVL("accountNumber", ' ') NOT LIKE 'LVD%';
    END IF;
    IF v_bad > 0 THEN
        RAISE_APPLICATION_ERROR(-20001, 'Ids 101-120 are used by non-test customers/accounts. Nothing changed.');
    END IF;

    -- New 1000-id block in 950000-959999 every run, picked before the old rows are deleted and above any id already used
    -- as alert evidence: NEW's first transaction is always evidence, so a reused id would stop its alerts.
    SELECT GREATEST(
             NVL((SELECT MAX("id") FROM "TRANSACTIONS" WHERE "id" BETWEEN 950000 AND 959999), 949999),
             NVL((SELECT MAX("sourceRecordId") FROM "FRM_ALERT_GENERATED_FOR_DATA" WHERE "sourceRecordId" BETWEEN 950000 AND 959999), 949999))
      INTO v_id FROM dual;
    v_id := (TRUNC(v_id / 1000) + 1) * 1000 + 1;
    IF v_id > 959000 THEN
        RAISE_APPLICATION_ERROR(-20002, 'Id block 950000-959999 is used up. Nothing changed.');
    END IF;

    -- 2. Clean the previous run.
    DELETE FROM "TRANSACTIONS" WHERE "customer_Id" BETWEEN 101 AND 120 AND "referenceNumber" LIKE 'LVDH%';
    DBMS_OUTPUT.PUT_LINE('deleted old seed transactions: ' || SQL%ROWCOUNT);
    DELETE FROM "FRM_TXN_24H" WHERE "customer_Id" BETWEEN 101 AND 120;
    DBMS_OUTPUT.PUT_LINE('deleted FRM_TXN_24H rows: ' || SQL%ROWCOUNT);
    DELETE FROM "FRM_CUSTOMER_SUMMARY" WHERE "customer_Id" BETWEEN 101 AND 120;
    DELETE FROM "FRM_ACCOUNT_SUMMARY" WHERE "account_Id" BETWEEN 101 AND 120;

    -- 3. Customers, accounts, links.
    FOR i IN 101 .. 120 LOOP
        MERGE INTO "CUSTOMER_DETAILS" c
        USING (SELECT i AS id FROM dual) s ON (c."id" = s.id)
        WHEN MATCHED THEN UPDATE SET
            c."isIndividual" = 1, c."ucic" = 'LVDC' || TO_CHAR(i, 'FM0000'),
            c."panType" = CASE WHEN i = 101 THEN 'PAN' END, c."panCardNumber" = NULL,
            c."primaryMobileNumber" = CASE WHEN i IN (102, 103) THEN '9876501234' END,
            c."kycStatus" = CASE WHEN i = 104 THEN 'PENDING' END,
            c."rekycDueOn" = TIMESTAMP '2027-12-31 00:00:00', c."branchId" = 201,
            c."status" = 'APPROVED', c."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "isIndividual", "ucic", "panType", "primaryMobileNumber", "kycStatus",
            "rekycDueOn", "branchId", "status", "createdAt", "isDeleted")
        VALUES (i, 1, 'LVDC' || TO_CHAR(i, 'FM0000'), CASE WHEN i = 101 THEN 'PAN' END,
            CASE WHEN i IN (102, 103) THEN '9876501234' END, CASE WHEN i = 104 THEN 'PENDING' END,
            TIMESTAMP '2027-12-31 00:00:00', 201, 'APPROVED', SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT" a
        USING (SELECT i AS id FROM dual) s ON (a."id" = s.id)
        WHEN MATCHED THEN UPDATE SET
            a."accountNumber" = 'LVD' || TO_CHAR(i, 'FM0000'), a."accountCode" = 'LVD' || TO_CHAR(i, 'FM0000'),
            a."branch_Id" = 201, a."scheme_Id" = 2, a."currentStatus" = 0,
            a."dateOfOpening" = CASE WHEN i = 111 THEN TO_CHAR(d - 4, 'YYYY-MM-DD') ELSE '2025-01-01' END,
            a."ucic" = 'LVDC' || TO_CHAR(i, 'FM0000'), a."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "accountNumber", "accountCode", "branch_Id", "scheme_Id", "currentStatus",
            "dateOfOpening", "ucic", "createdAt", "isDeleted")
        VALUES (i, 'LVD' || TO_CHAR(i, 'FM0000'), 'LVD' || TO_CHAR(i, 'FM0000'), 201, 2, 0,
            CASE WHEN i = 111 THEN TO_CHAR(d - 4, 'YYYY-MM-DD') ELSE '2025-01-01' END,
            'LVDC' || TO_CHAR(i, 'FM0000'), SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT_CUSTOMER" ac
        USING (SELECT i AS id FROM dual) s ON (ac."id" = s.id)
        WHEN MATCHED THEN UPDATE SET ac."customer_Id" = i, ac."account_Id" = i, ac."customerAccountRelationshipType" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "account_Id", "customerAccountRelationshipType")
        VALUES (i, i, i, 0);
    END LOOP;

    -- 4. Transactions.
    v_first := v_id;

    -- PAN (no PAN): one FY credit before this month, month credits. Totals in step 5 do not depend on these dates.
    txn(101, d - 24 + 11/24, 0, 4, 4, 4, 100000, 'NEFT CR LVD PAN');
    txn(101, d - 12 + 11/24, 0, 4, 4, 4, 50000, 'NEFT CR LVD PAN');
    txn(101, d - 11 + 11/24, 0, 4, 4, 4, 50000, 'NEFT CR LVD PAN');
    txn(101, d - 10 + 11/24, 0, 4, 4, 4, 50000, 'NEFT CR LVD PAN');
    txn(101, d - 2 + 11/24, 0, 4, 4, 4, 20000, 'NEFT CR LVD PAN');

    -- 10 history days (d-21 .. d-12), CRD card only on the first 8. Nothing between d-9 and d-4, so the active A1.7
    -- rule (7 days) sees only 3 small SPC cash deposits before today.
    FOR k IN 0 .. 9 LOOP
        daily(d - 21 + k, k < 8);
    END LOOP;
    -- Last 3 days (the weekend in the first run).
    FOR k IN 1 .. 3 LOOP
        daily(d - k, TRUE);
    END LOOP;

    -- NEW: account opened d-4, credit 50,000 on d-3, UPI debit 2,000 on d-2.
    v_newcr := v_id;
    txn(111, d - 3 + 11/24, 0, 4, 4, 4, 50000, 'NEFT CR LVD NEW');
    txn(111, d - 2 + 11/24, 1, 7, 4, 4, 2000, 'UPI DR LVD NEW');

    -- 5. Summary rows (the values the nightly jobs built in the first run).
    s_pan := slots(132, 5);
    s_new := slots(132, 2);
    s_13 := slots(120, 13, 192, 13);
    s_11 := slots(120, 11, 192, 11);
    INSERT INTO "FRM_CUSTOMER_SUMMARY" ("customer_Id", "panMissing", "creditSumThisMonthWhilePanMissing",
        "creditCountThisMonthWhilePanMissing", "creditSumThisFyWhilePanMissing", "creditCountThisFyWhilePanMissing",
        "panCreditsThrough", "normalTxnStartTime", "normalTxnEndTime", "normalTxnSlotCountsMeta")
    VALUES (101, 1, 170000, 4, 270000, 5, d, '11:00:00', '11:04:59', s_pan);

    INSERT INTO "FRM_CUSTOMER_SUMMARY" ("customer_Id", "sharedMobileUcicCount", "sharedIdentityCustomers")
    VALUES (102, 2, '103:LVDC0103');
    INSERT INTO "FRM_CUSTOMER_SUMMARY" ("customer_Id", "sharedMobileUcicCount", "sharedIdentityCustomers")
    VALUES (103, 2, '102:LVDC0102');
    INSERT INTO "FRM_CUSTOMER_SUMMARY" ("customer_Id", "kycBad") VALUES (104, 1);

    INSERT INTO "FRM_CUSTOMER_SUMMARY" ("customer_Id", "avgDailyDebitAmount", "debitSumMeta", "debitDaysMeta",
        "upiAvgDailyDebitAmount", "upiDebitSumMeta", "upiDebitDaysMeta", "cashAvgDailyCreditAmount", "cashCreditSumMeta",
        "cashCreditDaysMeta", "cardAvgPurchaseAmount", "cardPurchaseSumMeta", "cardPurchaseCountMeta",
        "normalTxnStartTime", "normalTxnEndTime", "normalTxnSlotCountsMeta")
    SELECT 105, 10000, 130000, 13, 2000, 26000, 13, NULL, 0, 0, NULL, 0, 0, '10:00:00', '16:04:59', s_13 FROM dual UNION ALL
    SELECT 106, 5000, 65000, 13, NULL, 0, 0, NULL, 0, 0, NULL, 0, 0, '10:00:00', '16:04:59', s_13 FROM dual UNION ALL
    SELECT 107, NULL, 0, 0, NULL, 0, 0, 5000, 65000, 13, NULL, 0, 0, '10:00:00', '16:04:59', s_13 FROM dual UNION ALL
    SELECT 108, 12000, 132000, 11, NULL, 0, 0, NULL, 0, 0, 2000, 22000, 11, '10:00:00', '16:04:59', s_11 FROM dual UNION ALL
    SELECT 111, NULL, 2000, 1, NULL, 2000, 1, NULL, 0, 0, NULL, 0, 0, NULL, NULL, s_new FROM dual;

    INSERT INTO "FRM_CUSTOMER_SUMMARY" ("customer_Id", "normalTxnStartTime", "normalTxnEndTime", "normalTxnSlotCountsMeta")
    SELECT 109, '10:00:00', '16:04:59', s_13 FROM dual UNION ALL
    SELECT 110, '10:00:00', '16:04:59', s_13 FROM dual;

    INSERT INTO "FRM_ACCOUNT_SUMMARY" ("account_Id", "newAcctCreditSum", "newAcctCreditCount", "newAcctDebitSum",
        "newAcctDebitCount", "newAcctFirstTxnId", "newAcctFirstTxnAt")
    VALUES (111, 50000, 1, 2000, 1, v_newcr, d - 3 + 11/24);

    COMMIT;

    -- 6. Report.
    SELECT COUNT(*) INTO v_rules FROM "FRM_RULE" WHERE "name" LIKE 'LVD %' AND "status" = 'ACTIVE';
    SELECT NVL(MAX("sourceRecordId"), 959999) INTO v_send FROM "FRM_ALERT_GENERATED_FOR_DATA" WHERE "sourceRecordId" >= 960000;
    v_send := (TRUNC(v_send / 1000) + 1) * 1000;

    DBMS_OUTPUT.PUT_LINE('inserted transactions ' || v_first || ' .. ' || (v_id - 1) || ' (' || (v_id - v_first) || ' rows)');
    DBMS_OUTPUT.PUT_LINE('summary rows written for 101-111; alert day = ' || TO_CHAR(d, 'YYYY-MM-DD'));
    DBMS_OUTPUT.PUT_LINE('active LVD rules: ' || v_rules || ' (expected 22)');
    DBMS_OUTPUT.PUT_LINE('now run: powershell -ExecutionPolicy Bypass -File D:\CBS\frm_live_rule_test\send_monday_transactions.ps1 -IdBase ' || v_send);
END;
/
