-- B6.5 Transactions outside normal hours (transactionsOutsideNormalHoursTodayLive) - test seed
-- Oracle, FRM schema. Run in SQL Developer (F5, as a script) or sqlplus, on the day you test.
--
-- What it does (one transaction, safe to re-run):
--   1. Creates (or resets) customer + account + account link 403 (OUT), branch v_branch, scheme v_scheme.
--   2. Deletes this account's earlier test rows: TRANSACTIONS (referenceNumber FLT...), FRM_TXN_24H, summary rows.
--   3. Inserts the history transactions into TRANSACTIONS, and the ones within 24h of the trigger also into FRM_TXN_24H
--      (what the live API / hourly FrmTxn24hPurgeJob would have written).
--    Also writes the customer's normal hours into FRM_CUSTOMER_SUMMARY (what the 01:30 job builds).
--   4. Inserts the trigger transaction(s) into TRANSACTIONS and PRINTS the PowerShell call(s) that send them to the
--      live API. Inserting into TRANSACTIONS alone never raises a live alert: only the API call does.
--
-- Create the FRM rule in the UI with:
--  Rule key  : transactionsOutsideNormalHoursTodayLive
--  Parameters: none
--  Condition : >= 3
--
-- Rule dates: a rule created today is effective TOMORROW (effectiveFrom = start date + 1), and the live API picks rules
-- by the transaction's date. Either run this script tomorrow, or set v_day := TRUNC(SYSDATE) + 1 below to test today.
-- Old alerts are kept. Every run uses new transaction ids, so the alert duplicate check never blocks a re-run.

SET SERVEROUTPUT ON SIZE UNLIMITED

DECLARE
    v_day     DATE          := TRUNC(SYSDATE);
    v_branch  NUMBER        := 201;
    v_scheme  NUMBER        := 2;
    v_url     VARCHAR2(200) := 'http://localhost:5007/common/frm/live-alerts/evaluate-transaction';

    c_id      CONSTANT NUMBER       := 403;
    c_code    CONSTANT VARCHAR2(10) := 'OUT';
    c_opened  VARCHAR2(10);
    v_trg     DATE;
    v_id      NUMBER;
    v_first   NUMBER;
    v_hist    NUMBER := 0;
    v_bad     NUMBER;
    v_first_txn NUMBER;
    v_slots   VARCHAR2(4000);

    -- type: 0 Credit, 1 Debit | mode: 0 Cash, 1 Cheque, 4 NEFT, 5 RTGS, 6 IMPS, 7 UPI, 8 Card
    -- channel: 0 Branch, 1 ATM, 3 Clearing, 4 EChannel, 6 POS | category: 0 Withdrawal, 1 Deposit, 4 Transfer
    PROCEDURE ins_txn(p_at DATE, p_type NUMBER, p_mode NUMBER, p_channel NUMBER, p_category NUMBER,
                      p_amount NUMBER, p_narration VARCHAR2) IS
    BEGIN
        INSERT INTO "TRANSACTIONS" ("id", "referenceNumber", "type", "category", "amount", "runningBalance", "status",
            "currency", "transactionDateTime", "valueDateTime", "narration", "channel", "modeOfTransaction",
            "account_Id", "customer_Id", "branch_Id", "isReversed", "isDeleted")
        VALUES (v_id, 'FLT' || v_id, p_type, p_category, p_amount, 0, 'SUCCESS',
            'INR', p_at, p_at, p_narration, p_channel, p_mode,
            c_id, c_id, v_branch, 0, 0);
    END;

    -- History row: TRANSACTIONS always, FRM_TXN_24H when within 24h before the trigger.
    PROCEDURE hist(p_at DATE, p_type NUMBER, p_mode NUMBER, p_channel NUMBER, p_category NUMBER,
                   p_amount NUMBER, p_narration VARCHAR2) IS
    BEGIN
        ins_txn(p_at, p_type, p_mode, p_channel, p_category, p_amount, p_narration);
        IF p_at >= v_trg - 1 AND p_at <= v_trg THEN
            INSERT INTO "FRM_TXN_24H" ("Id", "account_Id", "customer_Id", "transactionDateTime", "amount", "type",
                "modeOfTransaction", "channel", "category", "flags")
            VALUES (v_id, c_id, c_id, p_at, p_amount, CASE p_type WHEN 0 THEN 'Credit' ELSE 'Debit' END,
                CASE WHEN UPPER(p_narration) LIKE '%BY CASH%' THEN 0 ELSE p_mode END, p_channel, p_category, 0);
        END IF;
        v_hist := v_hist + 1;
        v_id := v_id + 1;
    END;

    -- Trigger row: TRANSACTIONS only (the API writes FRM_TXN_24H), then print the API call.
    PROCEDURE trig(p_at DATE, p_type NUMBER, p_mode NUMBER, p_channel NUMBER, p_category NUMBER,
                   p_amount NUMBER, p_narration VARCHAR2, p_expect VARCHAR2) IS
        v_json VARCHAR2(4000);
    BEGIN
        ins_txn(p_at, p_type, p_mode, p_channel, p_category, p_amount, p_narration);
        v_json := '{"transactionId":' || v_id || ',"referenceNumber":"FLT' || v_id || '"' ||
                  ',"account_Id":' || c_id || ',"customer_Id":' || c_id || ',"branch_Id":' || v_branch ||
                  ',"type":' || p_type || ',"modeOfTransaction":' || NVL(TO_CHAR(p_mode), 'null') ||
                  ',"channel":' || NVL(TO_CHAR(p_channel), 'null') || ',"category":' || NVL(TO_CHAR(p_category), 'null') ||
                  ',"amount":' || TO_CHAR(p_amount, 'FM9999999999990.00') ||
                  ',"transactionDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                  ',"valueDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                  ',"narration":"' || p_narration || '"' ||
                  CASE WHEN p_mode = 1 THEN ',"instrumentNumber":"' || LPAD(MOD(v_id, 1000000), 6, '0') || '"' END || '}';
        DBMS_OUTPUT.PUT_LINE('');
        DBMS_OUTPUT.PUT_LINE('# ' || TO_CHAR(p_at, 'HH24:MI') || ' id ' || v_id || ' -> expected: ' || p_expect);
        DBMS_OUTPUT.PUT_LINE('Invoke-RestMethod -Method Post -Uri ''' || v_url ||
            ''' -Headers @{Authorization=''Bearer live-test''} -ContentType ''application/json'' -Body ''' || v_json ||
            ''' | ConvertTo-Json -Depth 6');
        v_id := v_id + 1;
    END;

    -- 5-minute slot counts as FrmCustomerSummaryJob stores them: slot 120 = 10:00, slot 192 = 16:00.
    FUNCTION slots(p_a NUMBER, p_a_count NUMBER, p_b NUMBER, p_b_count NUMBER) RETURN VARCHAR2 IS
    BEGIN
        RETURN RPAD(',', p_a, ',') || p_a_count || RPAD(',', p_b - p_a, ',') || p_b_count;
    END;

BEGIN
    c_opened := '2025-01-01';
    v_trg := v_day + NUMTODSINTERVAL(1220, 'MINUTE');

    -- 1. Safety: the ids must be free or already this test's rows.
    SELECT COUNT(*) INTO v_bad FROM "CUSTOMER_DETAILS" WHERE "id" = c_id AND NVL("ucic", ' ') <> 'FLTC' || TO_CHAR(c_id, 'FM0000');
    IF v_bad = 0 THEN
        SELECT COUNT(*) INTO v_bad FROM "ACCOUNT" WHERE "id" = c_id AND NVL("accountNumber", ' ') <> 'FLT' || TO_CHAR(c_id, 'FM0000');
    END IF;
    IF v_bad = 0 THEN
        SELECT COUNT(*) INTO v_bad FROM "ACCOUNT_CUSTOMER" WHERE "id" = c_id AND (NVL("account_Id", -1) <> c_id OR NVL("customer_Id", -1) <> c_id);
    END IF;
    IF v_bad > 0 THEN
        RAISE_APPLICATION_ERROR(-20001, 'Id ' || c_id || ' is used by a real customer/account/link. Change c_id. Nothing changed.');
    END IF;

    -- New 100-id block in 9800000-9899999, above every id already used there (TRANSACTIONS, FRM_TXN_24H, alert evidence).
    SELECT GREATEST(
             NVL((SELECT MAX("id") FROM "TRANSACTIONS" WHERE "id" BETWEEN 9800000 AND 9899999), 9799999),
             NVL((SELECT MAX("Id") FROM "FRM_TXN_24H" WHERE "Id" BETWEEN 9800000 AND 9899999), 9799999),
             NVL((SELECT MAX("sourceRecordId") FROM "FRM_ALERT_GENERATED_FOR_DATA" WHERE "sourceRecordId" BETWEEN 9800000 AND 9899999), 9799999))
      INTO v_id FROM dual;
    v_id := (TRUNC(v_id / 100) + 1) * 100 + 1;
    IF v_id > 9899800 THEN
        RAISE_APPLICATION_ERROR(-20002, 'Id block 9800000-9899999 is used up. Nothing changed.');
    END IF;

    -- 2. Clean this account's previous run.
    DELETE FROM "TRANSACTIONS" WHERE "account_Id" = c_id AND "referenceNumber" LIKE 'FLT%';
    DELETE FROM "FRM_TXN_24H" WHERE "account_Id" = c_id;
    DELETE FROM "FRM_CUSTOMER_SUMMARY" WHERE "customer_Id" = c_id;
    DELETE FROM "FRM_ACCOUNT_SUMMARY" WHERE "account_Id" = c_id;

    -- 3. Customer, account, link.
    MERGE INTO "CUSTOMER_DETAILS" c
    USING (SELECT c_id AS id FROM dual) s ON (c."id" = s.id)
    WHEN MATCHED THEN UPDATE SET
        c."isIndividual" = 1, c."ucic" = 'FLTC' || TO_CHAR(c_id, 'FM0000'), c."kycStatus" = NULL,
        c."rekycDueOn" = TIMESTAMP '2030-12-31 00:00:00', c."branchId" = v_branch, c."status" = 'APPROVED', c."isDeleted" = 0
    WHEN NOT MATCHED THEN INSERT ("id", "isIndividual", "ucic", "rekycDueOn", "branchId", "status", "createdAt", "isDeleted")
    VALUES (c_id, 1, 'FLTC' || TO_CHAR(c_id, 'FM0000'), TIMESTAMP '2030-12-31 00:00:00', v_branch, 'APPROVED', SYSTIMESTAMP, 0);

    MERGE INTO "ACCOUNT" a
    USING (SELECT c_id AS id FROM dual) s ON (a."id" = s.id)
    WHEN MATCHED THEN UPDATE SET
        a."accountNumber" = 'FLT' || TO_CHAR(c_id, 'FM0000'), a."accountCode" = 'FLT' || TO_CHAR(c_id, 'FM0000'),
        a."branch_Id" = v_branch, a."scheme_Id" = v_scheme, a."currentStatus" = 0, a."dateOfOpening" = c_opened,
        a."ucic" = 'FLTC' || TO_CHAR(c_id, 'FM0000'), a."isDeleted" = 0
    WHEN NOT MATCHED THEN INSERT ("id", "accountNumber", "accountCode", "branch_Id", "scheme_Id", "currentStatus",
        "dateOfOpening", "ucic", "createdAt", "isDeleted")
    VALUES (c_id, 'FLT' || TO_CHAR(c_id, 'FM0000'), 'FLT' || TO_CHAR(c_id, 'FM0000'), v_branch, v_scheme, 0,
        c_opened, 'FLTC' || TO_CHAR(c_id, 'FM0000'), SYSTIMESTAMP, 0);

    MERGE INTO "ACCOUNT_CUSTOMER" ac
    USING (SELECT c_id AS id FROM dual) s ON (ac."id" = s.id)
    WHEN MATCHED THEN UPDATE SET ac."customer_Id" = c_id, ac."account_Id" = c_id, ac."customerAccountRelationshipType" = 0
    WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "account_Id", "customerAccountRelationshipType")
    VALUES (c_id, c_id, c_id, 0);

    -- 4. History.
    v_first := v_id;
    -- Normal hours: 10 days with one credit at 10:00 and one at 16:00 -> 10th-90th percentile = 10:00:00 - 16:04:59.
    FOR k IN 1 .. 10 LOOP
        hist(v_day - k + NUMTODSINTERVAL(600, 'MINUTE'), 0, 4, 4, 4, 5000, 'NEFT CR FLT OUT');
        hist(v_day - k + NUMTODSINTERVAL(960, 'MINUTE'), 0, 4, 4, 4, 5000, 'NEFT CR FLT OUT');
    END LOOP;
    -- Today: 2 odd-hour debits already done, plus one inside normal hours (not counted).
    hist(v_day + NUMTODSINTERVAL(720, 'MINUTE'), 1, 7, 4, 4, 500, 'UPI DR FLT OUT');
    hist(v_day + NUMTODSINTERVAL(1140, 'MINUTE'), 1, 7, 4, 4, 500, 'UPI DR FLT OUT');
    hist(v_day + NUMTODSINTERVAL(1180, 'MINUTE'), 1, 7, 4, 4, 500, 'UPI DR FLT OUT');

    -- Normal hours the 01:30 FrmCustomerSummaryJob builds from the history above (so no need to wait for the cron).
    v_slots := slots(120, 10, 192, 10);  -- slots() is PL/SQL-only: call it before the INSERT
    INSERT INTO "FRM_CUSTOMER_SUMMARY" ("customer_Id", "normalTxnStartTime", "normalTxnEndTime", "normalTxnSlotCountsMeta")
    VALUES (c_id, '10:00:00', '16:04:59', v_slots);

    DBMS_OUTPUT.PUT_LINE('OUT account/customer ' || c_id || ' (FLT' || TO_CHAR(c_id, 'FM0000') || ') opened ' || c_opened ||
        ', test day ' || TO_CHAR(v_day, 'YYYY-MM-DD') || ', history rows ' || v_hist || ' (ids ' || v_first || ' .. ' || (v_id - 1) || ')');
    DBMS_OUTPUT.PUT_LINE('Create/approve the rule first, then run these PowerShell lines in order (FRM on v_url):');

    -- 5. Trigger(s).
    trig(v_day + NUMTODSINTERVAL(1220, 'MINUTE'), 1, 7, 4, 4, 500, 'UPI DR FLT OUT', 'B6.5 odd-hour count today 3 (19:00, 19:40, 20:20) -> ALERT');

    COMMIT;
END;
/
