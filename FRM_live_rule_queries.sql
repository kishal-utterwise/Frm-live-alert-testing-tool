-- FRM live rule test queries (Oracle, FRM schema). Same 12 queries as FRM_live_rule_queries.json.
-- Run ONE block at a time (F5 in SQL Developer). The comment above each block has the rule setup, the job to run and the
-- Postman body that raises the alert.

SET SERVEROUTPUT ON SIZE UNLIMITED

/*
A4.1 UPI debits spike vs daily normal
Rule key   : upiDebitsTodayTimesDailyAverage
Parameters : ThresholdAmount = 5000
Condition  : >= 3   (test values, not bank thresholds)

1. Run this block.
2. Job: Customer summary job (FrmCustomerSummaryJob). If it already succeeded today, first run:
   DELETE FROM "FRM_JOB_STATE" WHERE "jobName" IN ('FrmCustomerSummaryJob.Normals', 'FrmCustomerSummaryJob.NormalHours');  COMMIT;
3. Send the body below in Postman, any time on the same day.
   POST http://localhost:5007/common/frm/live-alerts/evaluate-transaction   (header Authorization: Bearer live-test)
Expected   : alert. (4000 + 8000 + 8000) / 2000 per day = 10

POSTMAN BODY:
{
    "transactionId": 1600313001,
    "referenceNumber": "FLT1600313001",
    "account_Id": 313,
    "customer_Id": 313,
    "branch_Id": 201,
    "type": 1,
    "category": 4,
    "amount": 8000,
    "transactionDateTime": "2026-12-24T23:51:00",
    "valueDateTime": "2026-12-24T23:51:00",
    "modeOfTransaction": 7,
    "channel": 4,
    "narration": "UPI DR FLT SPU"
}

The rows of this block are dated 23:50 of the day you run it, so the body (23:51) always matches.
On another day: change 2026-12-24 in the body to that day.
To raise another alert: run the block again and increase transactionId by 1 (an id that already raised an alert is ignored).
*/
DECLARE
    v_now    DATE          := TRUNC(SYSDATE) + 23/24 + 50/1440;   -- rows are dated 23:50 of today, so the fixed 23:51 body in the comment matches
    v_branch NUMBER        := 201;
    v_scheme NUMBER        := 2;
    v_url    VARCHAR2(200) := 'http://localhost:5007/common/frm/live-alerts/evaluate-transaction';
    c_id     CONSTANT NUMBER := 313;   -- customer id = account id of the customer that transacts
    v_id     NUMBER;
    v_bad    NUMBER;
    v_ts     DATE;
    v_slot   NUMBER;
    v_n      NUMBER := 0;   -- rows written to FRM_TXN_24H
    v_sum1   NUMBER;
    v_cnt1   NUMBER;
    v_sum2   NUMBER;
    v_cnt2   NUMBER;
    v_calls  VARCHAR2(32767);
    v_json   VARCHAR2(4000);
    v_payloads VARCHAR2(32767);
    c_id_from CONSTANT NUMBER := 1500000000 + c_id * 100000;   -- this rule's own transaction id range (100000 ids)
    v_bal    NUMBER := 0;   -- running balance of c_id

    FUNCTION ago(p_minutes NUMBER) RETURN DATE IS BEGIN RETURN v_now - NUMTODSINTERVAL(p_minutes, 'MINUTE'); END;

    -- Customer, name, address, account and link for id p_id. Also removes this customer's earlier test TRANSACTIONS and FRM_TXN_24H rows.
    -- UCIC = 8000000 + id. Account number = branch code + GL head (3) + account code (6), as the Data-Mapper builds it.
    -- PAN (ZZZP.), Aadhaar (starts with 1), email (example.com) and address are dummy values of valid length.
    PROCEDURE setup(p_id NUMBER, p_salutation VARCHAR2, p_first VARCHAR2, p_middle VARCHAR2, p_last VARCHAR2,
                    p_gender VARCHAR2, p_dob VARCHAR2, p_address VARCHAR2, p_area VARCHAR2, p_pincode VARCHAR2,
                    p_opened VARCHAR2 DEFAULT '2021-06-14', p_balance NUMBER DEFAULT 150000,
                    p_pan_missing BOOLEAN DEFAULT FALSE, p_kyc VARCHAR2 DEFAULT 'COMPLETED', p_mobile VARCHAR2 DEFAULT NULL) IS
        v_old_ucic VARCHAR2(20)  := 'FLTC' || TO_CHAR(p_id, 'FM0000');   -- UCIC written by the older version of these scripts
        v_ucic     VARCHAR2(20)  := TO_CHAR(8000000 + p_id);
        v_accode   VARCHAR2(20)  := TO_CHAR(900000 + p_id);
        v_mobile   VARCHAR2(10)  := NVL(p_mobile, '90000' || TO_CHAR(p_id, 'FM00000'));
        v_aadhaar  VARCHAR2(12)  := '1000' || TO_CHAR(p_id, 'FM00000000');
        v_email    VARCHAR2(100) := LOWER(p_first || '.' || p_last) || '@example.com';
        v_row_id   NUMBER        := 9800000 + p_id;                      -- id of the name and address rows
        v_pan      VARCHAR2(10);
        v_kyc_date DATE;
        v_br_code  VARCHAR2(20);
        v_gl_id    NUMBER;
        v_gl_head  VARCHAR2(20);
        v_acno     VARCHAR2(40);
    BEGIN
        IF NOT p_pan_missing THEN
            v_pan := 'ZZZP' || UPPER(SUBSTR(p_last, 1, 1)) || TO_CHAR(p_id, 'FM0000') || 'Z';
        END IF;
        IF p_kyc = 'COMPLETED' THEN
            v_kyc_date := TO_DATE(p_opened, 'YYYY-MM-DD');
        END IF;

        SELECT MAX(REGEXP_SUBSTR("code", '[0-9]+')) INTO v_br_code FROM "BRANCH" WHERE "id" = v_branch;
        SELECT MAX(g."id"), MAX(TO_CHAR(g."accountHead")) INTO v_gl_id, v_gl_head
          FROM "SCHEME" s JOIN "GENERAL_LEDGER" g ON g."id" = s."generalLedger_Id" WHERE s."id" = v_scheme;
        v_br_code := NVL(v_br_code, TO_CHAR(v_branch));
        v_gl_head := NVL(v_gl_head, TO_CHAR(v_scheme));
        v_acno := LPAD(v_br_code, GREATEST(LENGTH(v_br_code), 2), '0') || LPAD(v_gl_head, GREATEST(LENGTH(v_gl_head), 3), '0') || v_accode;

        SELECT COUNT(*) INTO v_bad FROM dual WHERE
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT_CUSTOMER" WHERE "id" = p_id AND (NVL("account_Id", -1) <> p_id OR NVL("customer_Id", -1) <> p_id)) OR
            EXISTS (SELECT 1 FROM "INDIVIDUAL_CUSTOMERS" WHERE "id" = v_row_id AND "customerDetails_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_ADDRESS_DETAILS" WHERE "id" = v_row_id AND "customer_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "ucic" = v_ucic AND "id" <> p_id) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "accountNumber" = v_acno AND "id" <> p_id);
        IF v_bad > 0 THEN
            RAISE_APPLICATION_ERROR(-20001, 'Id ' || p_id || ', UCIC ' || v_ucic || ' or account number ' || v_acno || ' belongs to another customer/account. Change the id. Nothing changed.');
        END IF;

        DELETE FROM "TRANSACTIONS" WHERE "customer_Id" = p_id AND "referenceNumber" LIKE 'FLT%';
        DELETE FROM "FRM_TXN_24H" WHERE "customer_Id" = p_id OR "account_Id" = p_id;

        MERGE INTO "CUSTOMER_DETAILS" c USING (SELECT p_id AS id FROM dual) s ON (c."id" = s.id)
        WHEN MATCHED THEN UPDATE SET c."isIndividual" = 1, c."ucic" = v_ucic, c."panType" = 'PAN', c."panCardNumber" = v_pan,
            c."aadhaarNumber" = v_aadhaar, c."primaryMobileNumber" = v_mobile, c."altMobileNumber" = NULL, c."emailAddress" = v_email,
            c."riskCategory" = 'LOW', c."kycStatus" = p_kyc, c."kycDate" = v_kyc_date, c."lastRekycOn" = v_kyc_date,
            c."rekycDueOn" = TIMESTAMP '2030-12-31 00:00:00', c."branchId" = v_branch, c."status" = 'APPROVED', c."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "isIndividual", "ucic", "panType", "panCardNumber", "aadhaarNumber", "primaryMobileNumber",
            "emailAddress", "riskCategory", "kycStatus", "kycDate", "lastRekycOn", "rekycDueOn", "branchId", "status", "createdAt", "isDeleted")
            VALUES (p_id, 1, v_ucic, 'PAN', v_pan, v_aadhaar, v_mobile, v_email, 'LOW', p_kyc, v_kyc_date, v_kyc_date,
            TIMESTAMP '2030-12-31 00:00:00', v_branch, 'APPROVED', SYSTIMESTAMP, 0);

        MERGE INTO "INDIVIDUAL_CUSTOMERS" i USING (SELECT p_id AS id FROM dual) s ON (i."customerDetails_Id" = s.id)
        WHEN MATCHED THEN UPDATE SET i."salutation" = p_salutation, i."firstName" = p_first, i."middleName" = p_middle, i."lastName" = p_last,
            i."gender" = p_gender, i."dateOfBirth" = p_dob, i."nationality" = 'Indian', i."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customerDetails_Id", "salutation", "firstName", "middleName", "lastName", "gender",
            "dateOfBirth", "nationality", "isDeleted")
            VALUES (v_row_id, p_id, p_salutation, p_first, p_middle, p_last, p_gender, p_dob, 'Indian', 0);

        MERGE INTO "CUSTOMER_ADDRESS_DETAILS" d USING (SELECT v_row_id AS id FROM dual) s ON (d."id" = s.id)
        WHEN MATCHED THEN UPDATE SET d."addressLine1" = p_address, d."addressLine2" = p_area, d."cityName" = 'Pune',
            d."stateName" = 'Maharashtra', d."countryName" = 'India', d."pincodeName" = p_pincode, d."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "addressLine1", "addressLine2", "cityName", "stateName", "countryName",
            "pincodeName", "createdAt", "isDeleted")
            VALUES (v_row_id, p_id, p_address, p_area, 'Pune', 'Maharashtra', 'India', p_pincode, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT" a USING (SELECT p_id AS id FROM dual) s ON (a."id" = s.id)
        WHEN MATCHED THEN UPDATE SET a."accountNumber" = v_acno, a."accountCode" = v_accode, a."branch_Id" = v_branch,
            a."scheme_Id" = v_scheme, a."generalLedger_Id" = v_gl_id, a."currentStatus" = 0, a."dateOfOpening" = p_opened,
            a."actualBalance" = p_balance, a."shadowBalance" = p_balance, a."ucic" = v_ucic, a."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "accountNumber", "accountCode", "branch_Id", "scheme_Id", "generalLedger_Id", "currentStatus",
            "dateOfOpening", "actualBalance", "shadowBalance", "ucic", "createdAt", "isDeleted")
            VALUES (p_id, v_acno, v_accode, v_branch, v_scheme, v_gl_id, 0, p_opened, p_balance, p_balance, v_ucic, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT_CUSTOMER" ac USING (SELECT p_id AS id FROM dual) s ON (ac."id" = s.id)
        WHEN MATCHED THEN UPDATE SET ac."customer_Id" = p_id, ac."account_Id" = p_id, ac."customerAccountRelationshipType" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "account_Id", "customerAccountRelationshipType") VALUES (p_id, p_id, p_id, 0);

        IF p_id = c_id THEN
            v_bal := p_balance;
        END IF;
        DBMS_OUTPUT.PUT_LINE('Customer ' || p_id || ': ' || p_salutation || ' ' || p_first || ' ' || p_middle || ' ' || p_last ||
            ', UCIC ' || v_ucic || ', account ' || v_acno || ', opened ' || p_opened || ', GL id ' || NVL(TO_CHAR(v_gl_id), 'none (scheme has no GL)'));
    END;

    -- Writes TRANSACTIONS, and FRM_TXN_24H too when the row is from the last 24 hours (that table holds only 24 hours;
    -- same mapping as FrmTxn24hPurgeJob). A trigger row is also queued as an API call, printed at the end.
    -- type 0 Credit / 1 Debit | mode 0 Cash, 1 Cheque, 4 NEFT, 5 RTGS, 6 IMPS, 7 UPI, 8 Card
    -- channel 0 Branch, 1 ATM, 3 Clearing, 4 EChannel, 6 POS | category 0 Withdrawal, 1 Deposit, 4 Transfer
    PROCEDURE txn(p_at DATE, p_type NUMBER, p_mode NUMBER, p_channel NUMBER, p_category NUMBER, p_amount NUMBER,
                  p_narration VARCHAR2, p_trigger BOOLEAN DEFAULT FALSE) IS
    BEGIN
        v_bal := v_bal + CASE p_type WHEN 0 THEN p_amount ELSE -p_amount END;
        INSERT INTO "TRANSACTIONS" ("id", "referenceNumber", "type", "category", "amount", "runningBalance", "status",
            "currency", "transactionDateTime", "valueDateTime", "narration", "channel", "modeOfTransaction",
            "account_Id", "customer_Id", "branch_Id", "isReversed", "isDeleted")
        VALUES (v_id, 'FLT' || v_id, p_type, p_category, p_amount, v_bal, 'SUCCESS', 'INR', p_at, p_at, p_narration,
            p_channel, p_mode, c_id, c_id, v_branch, 0, 0);

        IF p_at > v_now - 1 THEN
            INSERT INTO "FRM_TXN_24H" ("Id", "account_Id", "customer_Id", "transactionDateTime", "amount", "type",
                "modeOfTransaction", "channel", "category", "flags")
            VALUES (v_id, c_id, c_id, p_at, p_amount, CASE p_type WHEN 0 THEN 'Credit' ELSE 'Debit' END,
                CASE WHEN UPPER(p_narration) LIKE '%BY CASH%' THEN 0 ELSE p_mode END, p_channel, p_category, 0);
            v_n := v_n + 1;
        END IF;

        IF p_trigger THEN
            v_json := '{"transactionId":' || v_id || ',"referenceNumber":"FLT' || v_id || '","account_Id":' || c_id ||
                ',"customer_Id":' || c_id || ',"branch_Id":' || v_branch || ',"type":' || p_type ||
                ',"modeOfTransaction":' || p_mode || ',"channel":' || p_channel || ',"category":' || p_category ||
                ',"amount":' || p_amount ||
                ',"transactionDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"valueDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"narration":"' || p_narration || '"}';
            v_payloads := v_payloads || v_json || CHR(10);
            v_calls := v_calls || 'Invoke-RestMethod -Method Post -Uri ''' || v_url ||
                ''' -Headers @{Authorization=''Bearer live-test''} -ContentType ''application/json'' -Body ''' ||
                v_json || ''' | ConvertTo-Json -Depth 6' || CHR(10);
        END IF;
        v_id := v_id + 1;
    END;
BEGIN
    -- New ids every run: the next free block of 100 in this rule's own range, so rules never collide with each other,
    -- with real transactions, or with an earlier alert of this rule.
    SELECT GREATEST(
             NVL((SELECT MAX("id") FROM "TRANSACTIONS" WHERE "id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("Id") FROM "FRM_TXN_24H" WHERE "Id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("sourceRecordId") FROM "FRM_ALERT_GENERATED_FOR_DATA" WHERE "sourceRecordId" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1))
      INTO v_id FROM dual;
    v_id := (TRUNC(v_id / 100) + 1) * 100 + 1;
    IF v_id > c_id_from + 99900 THEN
        RAISE_APPLICATION_ERROR(-20002, 'Transaction id range of this rule is used up. Nothing changed.');
    END IF;

    setup(c_id, 'Mrs', 'Priya', 'Nitin', 'Joshi', 'FEMALE', '1988-06-25',
          'Flat 15, Sahyadri Society', 'Sadashiv Peth', '411030', p_opened => '2018-05-09');
    FOR k IN REVERSE 1 .. 10 LOOP
        v_ts := TRUNC(v_now) - k + NUMTODSINTERVAL(660, 'MINUTE');
        txn(v_ts, 1, 7, 4, 4, 2000, 'UPI DR FLT SPU');
    END LOOP;
    txn(ago(5), 1, 7, 4, 4, 4000, 'UPI DR FLT SPU');
    txn(v_now, 1, 7, 4, 4, 8000, 'UPI DR FLT SPU', TRUE);

    UPDATE "ACCOUNT" SET "actualBalance" = v_bal, "shadowBalance" = v_bal WHERE "id" = c_id;

    COMMIT;

    DBMS_OUTPUT.PUT_LINE('A4.1: TRANSACTIONS written for customer/account ' || c_id || ' at ' || TO_CHAR(v_now, 'YYYY-MM-DD HH24:MI'));
    DBMS_OUTPUT.PUT_LINE('FRM_TXN_24H: ' || v_n || ' row(s) of the last 24 hours written, incl. the trigger. FrmTxn24hPurgeJob is not needed.');
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 1 - run cron job(s): FrmCustomerSummaryJob (normals step; RESET first if it already ran today)');
    DBMS_OUTPUT.PUT_LINE('STEP 2 - check the data:');
    DBMS_OUTPUT.PUT_LINE('  SELECT "avgDailyDebitAmount", "upiAvgDailyDebitAmount", "cashAvgDailyCreditAmount", "cardAvgPurchaseAmount" FROM "FRM_CUSTOMER_SUMMARY" WHERE "customer_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected 2000, 2000, null, null');
    DBMS_OUTPUT.PUT_LINE('  SELECT COUNT(*) FROM "FRM_TXN_24H" WHERE "customer_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected ' || v_n);
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 3 - send to the live API. Postman body with the exact id and time of this run (one line = one request):');
    DBMS_OUTPUT.PUT_LINE(v_payloads);
    DBMS_OUTPUT.PUT_LINE('or the same in PowerShell:');
    DBMS_OUTPUT.PUT_LINE(v_calls);
END;
/

/*
A15.5 Cash deposits spike vs daily normal
Rule key   : cashDepositsTodayTimesDailyAverage
Parameters : ThresholdAmount = 10000
Condition  : >= 3   (test values, not bank thresholds)

1. Run this block.
2. Job: Customer summary job (FrmCustomerSummaryJob). If it already succeeded today, first run:
   DELETE FROM "FRM_JOB_STATE" WHERE "jobName" IN ('FrmCustomerSummaryJob.Normals', 'FrmCustomerSummaryJob.NormalHours');  COMMIT;
3. Send the body below in Postman, any time on the same day.
   POST http://localhost:5007/common/frm/live-alerts/evaluate-transaction   (header Authorization: Bearer live-test)
Expected   : alert. (10000 + 20000 + 20000) / 5000 per day = 10

POSTMAN BODY:
{
    "transactionId": 1600315001,
    "referenceNumber": "FLT1600315001",
    "account_Id": 315,
    "customer_Id": 315,
    "branch_Id": 201,
    "type": 0,
    "category": 1,
    "amount": 20000,
    "transactionDateTime": "2026-12-24T23:51:00",
    "valueDateTime": "2026-12-24T23:51:00",
    "modeOfTransaction": 0,
    "channel": 0,
    "narration": "BY CASH FLT SPC"
}

The rows of this block are dated 23:50 of the day you run it, so the body (23:51) always matches.
On another day: change 2026-12-24 in the body to that day.
To raise another alert: run the block again and increase transactionId by 1 (an id that already raised an alert is ignored).
*/
DECLARE
    v_now    DATE          := TRUNC(SYSDATE) + 23/24 + 50/1440;   -- rows are dated 23:50 of today, so the fixed 23:51 body in the comment matches
    v_branch NUMBER        := 201;
    v_scheme NUMBER        := 2;
    v_url    VARCHAR2(200) := 'http://localhost:5007/common/frm/live-alerts/evaluate-transaction';
    c_id     CONSTANT NUMBER := 315;   -- customer id = account id of the customer that transacts
    v_id     NUMBER;
    v_bad    NUMBER;
    v_ts     DATE;
    v_slot   NUMBER;
    v_n      NUMBER := 0;   -- rows written to FRM_TXN_24H
    v_sum1   NUMBER;
    v_cnt1   NUMBER;
    v_sum2   NUMBER;
    v_cnt2   NUMBER;
    v_calls  VARCHAR2(32767);
    v_json   VARCHAR2(4000);
    v_payloads VARCHAR2(32767);
    c_id_from CONSTANT NUMBER := 1500000000 + c_id * 100000;   -- this rule's own transaction id range (100000 ids)
    v_bal    NUMBER := 0;   -- running balance of c_id

    -- Customer, name, address, account and link for id p_id. Also removes this customer's earlier test TRANSACTIONS and FRM_TXN_24H rows.
    -- UCIC = 8000000 + id. Account number = branch code + GL head (3) + account code (6), as the Data-Mapper builds it.
    -- PAN (ZZZP.), Aadhaar (starts with 1), email (example.com) and address are dummy values of valid length.
    PROCEDURE setup(p_id NUMBER, p_salutation VARCHAR2, p_first VARCHAR2, p_middle VARCHAR2, p_last VARCHAR2,
                    p_gender VARCHAR2, p_dob VARCHAR2, p_address VARCHAR2, p_area VARCHAR2, p_pincode VARCHAR2,
                    p_opened VARCHAR2 DEFAULT '2021-06-14', p_balance NUMBER DEFAULT 150000,
                    p_pan_missing BOOLEAN DEFAULT FALSE, p_kyc VARCHAR2 DEFAULT 'COMPLETED', p_mobile VARCHAR2 DEFAULT NULL) IS
        v_old_ucic VARCHAR2(20)  := 'FLTC' || TO_CHAR(p_id, 'FM0000');   -- UCIC written by the older version of these scripts
        v_ucic     VARCHAR2(20)  := TO_CHAR(8000000 + p_id);
        v_accode   VARCHAR2(20)  := TO_CHAR(900000 + p_id);
        v_mobile   VARCHAR2(10)  := NVL(p_mobile, '90000' || TO_CHAR(p_id, 'FM00000'));
        v_aadhaar  VARCHAR2(12)  := '1000' || TO_CHAR(p_id, 'FM00000000');
        v_email    VARCHAR2(100) := LOWER(p_first || '.' || p_last) || '@example.com';
        v_row_id   NUMBER        := 9800000 + p_id;                      -- id of the name and address rows
        v_pan      VARCHAR2(10);
        v_kyc_date DATE;
        v_br_code  VARCHAR2(20);
        v_gl_id    NUMBER;
        v_gl_head  VARCHAR2(20);
        v_acno     VARCHAR2(40);
    BEGIN
        IF NOT p_pan_missing THEN
            v_pan := 'ZZZP' || UPPER(SUBSTR(p_last, 1, 1)) || TO_CHAR(p_id, 'FM0000') || 'Z';
        END IF;
        IF p_kyc = 'COMPLETED' THEN
            v_kyc_date := TO_DATE(p_opened, 'YYYY-MM-DD');
        END IF;

        SELECT MAX(REGEXP_SUBSTR("code", '[0-9]+')) INTO v_br_code FROM "BRANCH" WHERE "id" = v_branch;
        SELECT MAX(g."id"), MAX(TO_CHAR(g."accountHead")) INTO v_gl_id, v_gl_head
          FROM "SCHEME" s JOIN "GENERAL_LEDGER" g ON g."id" = s."generalLedger_Id" WHERE s."id" = v_scheme;
        v_br_code := NVL(v_br_code, TO_CHAR(v_branch));
        v_gl_head := NVL(v_gl_head, TO_CHAR(v_scheme));
        v_acno := LPAD(v_br_code, GREATEST(LENGTH(v_br_code), 2), '0') || LPAD(v_gl_head, GREATEST(LENGTH(v_gl_head), 3), '0') || v_accode;

        SELECT COUNT(*) INTO v_bad FROM dual WHERE
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT_CUSTOMER" WHERE "id" = p_id AND (NVL("account_Id", -1) <> p_id OR NVL("customer_Id", -1) <> p_id)) OR
            EXISTS (SELECT 1 FROM "INDIVIDUAL_CUSTOMERS" WHERE "id" = v_row_id AND "customerDetails_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_ADDRESS_DETAILS" WHERE "id" = v_row_id AND "customer_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "ucic" = v_ucic AND "id" <> p_id) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "accountNumber" = v_acno AND "id" <> p_id);
        IF v_bad > 0 THEN
            RAISE_APPLICATION_ERROR(-20001, 'Id ' || p_id || ', UCIC ' || v_ucic || ' or account number ' || v_acno || ' belongs to another customer/account. Change the id. Nothing changed.');
        END IF;

        DELETE FROM "TRANSACTIONS" WHERE "customer_Id" = p_id AND "referenceNumber" LIKE 'FLT%';
        DELETE FROM "FRM_TXN_24H" WHERE "customer_Id" = p_id OR "account_Id" = p_id;

        MERGE INTO "CUSTOMER_DETAILS" c USING (SELECT p_id AS id FROM dual) s ON (c."id" = s.id)
        WHEN MATCHED THEN UPDATE SET c."isIndividual" = 1, c."ucic" = v_ucic, c."panType" = 'PAN', c."panCardNumber" = v_pan,
            c."aadhaarNumber" = v_aadhaar, c."primaryMobileNumber" = v_mobile, c."altMobileNumber" = NULL, c."emailAddress" = v_email,
            c."riskCategory" = 'LOW', c."kycStatus" = p_kyc, c."kycDate" = v_kyc_date, c."lastRekycOn" = v_kyc_date,
            c."rekycDueOn" = TIMESTAMP '2030-12-31 00:00:00', c."branchId" = v_branch, c."status" = 'APPROVED', c."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "isIndividual", "ucic", "panType", "panCardNumber", "aadhaarNumber", "primaryMobileNumber",
            "emailAddress", "riskCategory", "kycStatus", "kycDate", "lastRekycOn", "rekycDueOn", "branchId", "status", "createdAt", "isDeleted")
            VALUES (p_id, 1, v_ucic, 'PAN', v_pan, v_aadhaar, v_mobile, v_email, 'LOW', p_kyc, v_kyc_date, v_kyc_date,
            TIMESTAMP '2030-12-31 00:00:00', v_branch, 'APPROVED', SYSTIMESTAMP, 0);

        MERGE INTO "INDIVIDUAL_CUSTOMERS" i USING (SELECT p_id AS id FROM dual) s ON (i."customerDetails_Id" = s.id)
        WHEN MATCHED THEN UPDATE SET i."salutation" = p_salutation, i."firstName" = p_first, i."middleName" = p_middle, i."lastName" = p_last,
            i."gender" = p_gender, i."dateOfBirth" = p_dob, i."nationality" = 'Indian', i."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customerDetails_Id", "salutation", "firstName", "middleName", "lastName", "gender",
            "dateOfBirth", "nationality", "isDeleted")
            VALUES (v_row_id, p_id, p_salutation, p_first, p_middle, p_last, p_gender, p_dob, 'Indian', 0);

        MERGE INTO "CUSTOMER_ADDRESS_DETAILS" d USING (SELECT v_row_id AS id FROM dual) s ON (d."id" = s.id)
        WHEN MATCHED THEN UPDATE SET d."addressLine1" = p_address, d."addressLine2" = p_area, d."cityName" = 'Pune',
            d."stateName" = 'Maharashtra', d."countryName" = 'India', d."pincodeName" = p_pincode, d."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "addressLine1", "addressLine2", "cityName", "stateName", "countryName",
            "pincodeName", "createdAt", "isDeleted")
            VALUES (v_row_id, p_id, p_address, p_area, 'Pune', 'Maharashtra', 'India', p_pincode, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT" a USING (SELECT p_id AS id FROM dual) s ON (a."id" = s.id)
        WHEN MATCHED THEN UPDATE SET a."accountNumber" = v_acno, a."accountCode" = v_accode, a."branch_Id" = v_branch,
            a."scheme_Id" = v_scheme, a."generalLedger_Id" = v_gl_id, a."currentStatus" = 0, a."dateOfOpening" = p_opened,
            a."actualBalance" = p_balance, a."shadowBalance" = p_balance, a."ucic" = v_ucic, a."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "accountNumber", "accountCode", "branch_Id", "scheme_Id", "generalLedger_Id", "currentStatus",
            "dateOfOpening", "actualBalance", "shadowBalance", "ucic", "createdAt", "isDeleted")
            VALUES (p_id, v_acno, v_accode, v_branch, v_scheme, v_gl_id, 0, p_opened, p_balance, p_balance, v_ucic, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT_CUSTOMER" ac USING (SELECT p_id AS id FROM dual) s ON (ac."id" = s.id)
        WHEN MATCHED THEN UPDATE SET ac."customer_Id" = p_id, ac."account_Id" = p_id, ac."customerAccountRelationshipType" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "account_Id", "customerAccountRelationshipType") VALUES (p_id, p_id, p_id, 0);

        IF p_id = c_id THEN
            v_bal := p_balance;
        END IF;
        DBMS_OUTPUT.PUT_LINE('Customer ' || p_id || ': ' || p_salutation || ' ' || p_first || ' ' || p_middle || ' ' || p_last ||
            ', UCIC ' || v_ucic || ', account ' || v_acno || ', opened ' || p_opened || ', GL id ' || NVL(TO_CHAR(v_gl_id), 'none (scheme has no GL)'));
    END;

    -- Writes TRANSACTIONS, and FRM_TXN_24H too when the row is from the last 24 hours (that table holds only 24 hours;
    -- same mapping as FrmTxn24hPurgeJob). A trigger row is also queued as an API call, printed at the end.
    -- type 0 Credit / 1 Debit | mode 0 Cash, 1 Cheque, 4 NEFT, 5 RTGS, 6 IMPS, 7 UPI, 8 Card
    -- channel 0 Branch, 1 ATM, 3 Clearing, 4 EChannel, 6 POS | category 0 Withdrawal, 1 Deposit, 4 Transfer
    PROCEDURE txn(p_at DATE, p_type NUMBER, p_mode NUMBER, p_channel NUMBER, p_category NUMBER, p_amount NUMBER,
                  p_narration VARCHAR2, p_trigger BOOLEAN DEFAULT FALSE) IS
    BEGIN
        v_bal := v_bal + CASE p_type WHEN 0 THEN p_amount ELSE -p_amount END;
        INSERT INTO "TRANSACTIONS" ("id", "referenceNumber", "type", "category", "amount", "runningBalance", "status",
            "currency", "transactionDateTime", "valueDateTime", "narration", "channel", "modeOfTransaction",
            "account_Id", "customer_Id", "branch_Id", "isReversed", "isDeleted")
        VALUES (v_id, 'FLT' || v_id, p_type, p_category, p_amount, v_bal, 'SUCCESS', 'INR', p_at, p_at, p_narration,
            p_channel, p_mode, c_id, c_id, v_branch, 0, 0);

        IF p_at > v_now - 1 THEN
            INSERT INTO "FRM_TXN_24H" ("Id", "account_Id", "customer_Id", "transactionDateTime", "amount", "type",
                "modeOfTransaction", "channel", "category", "flags")
            VALUES (v_id, c_id, c_id, p_at, p_amount, CASE p_type WHEN 0 THEN 'Credit' ELSE 'Debit' END,
                CASE WHEN UPPER(p_narration) LIKE '%BY CASH%' THEN 0 ELSE p_mode END, p_channel, p_category, 0);
            v_n := v_n + 1;
        END IF;

        IF p_trigger THEN
            v_json := '{"transactionId":' || v_id || ',"referenceNumber":"FLT' || v_id || '","account_Id":' || c_id ||
                ',"customer_Id":' || c_id || ',"branch_Id":' || v_branch || ',"type":' || p_type ||
                ',"modeOfTransaction":' || p_mode || ',"channel":' || p_channel || ',"category":' || p_category ||
                ',"amount":' || p_amount ||
                ',"transactionDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"valueDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"narration":"' || p_narration || '"}';
            v_payloads := v_payloads || v_json || CHR(10);
            v_calls := v_calls || 'Invoke-RestMethod -Method Post -Uri ''' || v_url ||
                ''' -Headers @{Authorization=''Bearer live-test''} -ContentType ''application/json'' -Body ''' ||
                v_json || ''' | ConvertTo-Json -Depth 6' || CHR(10);
        END IF;
        v_id := v_id + 1;
    END;
BEGIN
    -- New ids every run: the next free block of 100 in this rule's own range, so rules never collide with each other,
    -- with real transactions, or with an earlier alert of this rule.
    SELECT GREATEST(
             NVL((SELECT MAX("id") FROM "TRANSACTIONS" WHERE "id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("Id") FROM "FRM_TXN_24H" WHERE "Id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("sourceRecordId") FROM "FRM_ALERT_GENERATED_FOR_DATA" WHERE "sourceRecordId" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1))
      INTO v_id FROM dual;
    v_id := (TRUNC(v_id / 100) + 1) * 100 + 1;
    IF v_id > c_id_from + 99900 THEN
        RAISE_APPLICATION_ERROR(-20002, 'Transaction id range of this rule is used up. Nothing changed.');
    END IF;

    setup(c_id, 'Mr', 'Ganesh', 'Baban', 'More', 'MALE', '1979-08-17',
          'Shop 5, Market Yard Road', 'Gultekdi', '411037', p_opened => '2015-03-11');
    FOR k IN REVERSE 1 .. 10 LOOP
        v_ts := v_now - k;
        txn(v_ts, 0, 0, 0, 1, 5000, 'BY CASH FLT SPC');
    END LOOP;
    txn(v_now, 0, 0, 0, 1, 10000, 'BY CASH FLT SPC');
    txn(v_now, 0, 0, 0, 1, 20000, 'BY CASH FLT SPC', TRUE);

    UPDATE "ACCOUNT" SET "actualBalance" = v_bal, "shadowBalance" = v_bal WHERE "id" = c_id;

    COMMIT;

    DBMS_OUTPUT.PUT_LINE('A15.5: TRANSACTIONS written for customer/account ' || c_id || ' at ' || TO_CHAR(v_now, 'YYYY-MM-DD HH24:MI'));
    DBMS_OUTPUT.PUT_LINE('FRM_TXN_24H: ' || v_n || ' row(s) of the last 24 hours written, incl. the trigger. FrmTxn24hPurgeJob is not needed.');
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 1 - run cron job(s): FrmCustomerSummaryJob (normals step; RESET first if it already ran today)');
    DBMS_OUTPUT.PUT_LINE('STEP 2 - check the data:');
    DBMS_OUTPUT.PUT_LINE('  SELECT "avgDailyDebitAmount", "upiAvgDailyDebitAmount", "cashAvgDailyCreditAmount", "cardAvgPurchaseAmount" FROM "FRM_CUSTOMER_SUMMARY" WHERE "customer_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected null, null, 5000, null');
    DBMS_OUTPUT.PUT_LINE('  SELECT COUNT(*) FROM "FRM_TXN_24H" WHERE "customer_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected ' || v_n);
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 3 - send to the live API. Postman body with the exact id and time of this run (one line = one request):');
    DBMS_OUTPUT.PUT_LINE(v_payloads);
    DBMS_OUTPUT.PUT_LINE('or the same in PowerShell:');
    DBMS_OUTPUT.PUT_LINE(v_calls);
END;
/

/*
A12.3 All debits spike vs daily normal
Rule key   : debitsTodayTimesDailyAverage
Parameters : ThresholdAmount = 10000
Condition  : >= 3   (test values, not bank thresholds)

1. Run this block.
2. Job: Customer summary job (FrmCustomerSummaryJob). If it already succeeded today, first run:
   DELETE FROM "FRM_JOB_STATE" WHERE "jobName" IN ('FrmCustomerSummaryJob.Normals', 'FrmCustomerSummaryJob.NormalHours');  COMMIT;
3. Send the body below in Postman, any time on the same day.
   POST http://localhost:5007/common/frm/live-alerts/evaluate-transaction   (header Authorization: Bearer live-test)
Expected   : alert. (10000 + 20000 + 20000) / 5000 per day = 10

POSTMAN BODY:
{
    "transactionId": 1600314001,
    "referenceNumber": "FLT1600314001",
    "account_Id": 314,
    "customer_Id": 314,
    "branch_Id": 201,
    "type": 1,
    "category": 4,
    "amount": 20000,
    "transactionDateTime": "2026-12-24T23:51:00",
    "valueDateTime": "2026-12-24T23:51:00",
    "modeOfTransaction": 4,
    "channel": 4,
    "narration": "NEFT DR FLT SPD"
}

The rows of this block are dated 23:50 of the day you run it, so the body (23:51) always matches.
On another day: change 2026-12-24 in the body to that day.
To raise another alert: run the block again and increase transactionId by 1 (an id that already raised an alert is ignored).
*/
DECLARE
    v_now    DATE          := TRUNC(SYSDATE) + 23/24 + 50/1440;   -- rows are dated 23:50 of today, so the fixed 23:51 body in the comment matches
    v_branch NUMBER        := 201;
    v_scheme NUMBER        := 2;
    v_url    VARCHAR2(200) := 'http://localhost:5007/common/frm/live-alerts/evaluate-transaction';
    c_id     CONSTANT NUMBER := 314;   -- customer id = account id of the customer that transacts
    v_id     NUMBER;
    v_bad    NUMBER;
    v_ts     DATE;
    v_slot   NUMBER;
    v_n      NUMBER := 0;   -- rows written to FRM_TXN_24H
    v_sum1   NUMBER;
    v_cnt1   NUMBER;
    v_sum2   NUMBER;
    v_cnt2   NUMBER;
    v_calls  VARCHAR2(32767);
    v_json   VARCHAR2(4000);
    v_payloads VARCHAR2(32767);
    c_id_from CONSTANT NUMBER := 1500000000 + c_id * 100000;   -- this rule's own transaction id range (100000 ids)
    v_bal    NUMBER := 0;   -- running balance of c_id

    -- Customer, name, address, account and link for id p_id. Also removes this customer's earlier test TRANSACTIONS and FRM_TXN_24H rows.
    -- UCIC = 8000000 + id. Account number = branch code + GL head (3) + account code (6), as the Data-Mapper builds it.
    -- PAN (ZZZP.), Aadhaar (starts with 1), email (example.com) and address are dummy values of valid length.
    PROCEDURE setup(p_id NUMBER, p_salutation VARCHAR2, p_first VARCHAR2, p_middle VARCHAR2, p_last VARCHAR2,
                    p_gender VARCHAR2, p_dob VARCHAR2, p_address VARCHAR2, p_area VARCHAR2, p_pincode VARCHAR2,
                    p_opened VARCHAR2 DEFAULT '2021-06-14', p_balance NUMBER DEFAULT 150000,
                    p_pan_missing BOOLEAN DEFAULT FALSE, p_kyc VARCHAR2 DEFAULT 'COMPLETED', p_mobile VARCHAR2 DEFAULT NULL) IS
        v_old_ucic VARCHAR2(20)  := 'FLTC' || TO_CHAR(p_id, 'FM0000');   -- UCIC written by the older version of these scripts
        v_ucic     VARCHAR2(20)  := TO_CHAR(8000000 + p_id);
        v_accode   VARCHAR2(20)  := TO_CHAR(900000 + p_id);
        v_mobile   VARCHAR2(10)  := NVL(p_mobile, '90000' || TO_CHAR(p_id, 'FM00000'));
        v_aadhaar  VARCHAR2(12)  := '1000' || TO_CHAR(p_id, 'FM00000000');
        v_email    VARCHAR2(100) := LOWER(p_first || '.' || p_last) || '@example.com';
        v_row_id   NUMBER        := 9800000 + p_id;                      -- id of the name and address rows
        v_pan      VARCHAR2(10);
        v_kyc_date DATE;
        v_br_code  VARCHAR2(20);
        v_gl_id    NUMBER;
        v_gl_head  VARCHAR2(20);
        v_acno     VARCHAR2(40);
    BEGIN
        IF NOT p_pan_missing THEN
            v_pan := 'ZZZP' || UPPER(SUBSTR(p_last, 1, 1)) || TO_CHAR(p_id, 'FM0000') || 'Z';
        END IF;
        IF p_kyc = 'COMPLETED' THEN
            v_kyc_date := TO_DATE(p_opened, 'YYYY-MM-DD');
        END IF;

        SELECT MAX(REGEXP_SUBSTR("code", '[0-9]+')) INTO v_br_code FROM "BRANCH" WHERE "id" = v_branch;
        SELECT MAX(g."id"), MAX(TO_CHAR(g."accountHead")) INTO v_gl_id, v_gl_head
          FROM "SCHEME" s JOIN "GENERAL_LEDGER" g ON g."id" = s."generalLedger_Id" WHERE s."id" = v_scheme;
        v_br_code := NVL(v_br_code, TO_CHAR(v_branch));
        v_gl_head := NVL(v_gl_head, TO_CHAR(v_scheme));
        v_acno := LPAD(v_br_code, GREATEST(LENGTH(v_br_code), 2), '0') || LPAD(v_gl_head, GREATEST(LENGTH(v_gl_head), 3), '0') || v_accode;

        SELECT COUNT(*) INTO v_bad FROM dual WHERE
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT_CUSTOMER" WHERE "id" = p_id AND (NVL("account_Id", -1) <> p_id OR NVL("customer_Id", -1) <> p_id)) OR
            EXISTS (SELECT 1 FROM "INDIVIDUAL_CUSTOMERS" WHERE "id" = v_row_id AND "customerDetails_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_ADDRESS_DETAILS" WHERE "id" = v_row_id AND "customer_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "ucic" = v_ucic AND "id" <> p_id) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "accountNumber" = v_acno AND "id" <> p_id);
        IF v_bad > 0 THEN
            RAISE_APPLICATION_ERROR(-20001, 'Id ' || p_id || ', UCIC ' || v_ucic || ' or account number ' || v_acno || ' belongs to another customer/account. Change the id. Nothing changed.');
        END IF;

        DELETE FROM "TRANSACTIONS" WHERE "customer_Id" = p_id AND "referenceNumber" LIKE 'FLT%';
        DELETE FROM "FRM_TXN_24H" WHERE "customer_Id" = p_id OR "account_Id" = p_id;

        MERGE INTO "CUSTOMER_DETAILS" c USING (SELECT p_id AS id FROM dual) s ON (c."id" = s.id)
        WHEN MATCHED THEN UPDATE SET c."isIndividual" = 1, c."ucic" = v_ucic, c."panType" = 'PAN', c."panCardNumber" = v_pan,
            c."aadhaarNumber" = v_aadhaar, c."primaryMobileNumber" = v_mobile, c."altMobileNumber" = NULL, c."emailAddress" = v_email,
            c."riskCategory" = 'LOW', c."kycStatus" = p_kyc, c."kycDate" = v_kyc_date, c."lastRekycOn" = v_kyc_date,
            c."rekycDueOn" = TIMESTAMP '2030-12-31 00:00:00', c."branchId" = v_branch, c."status" = 'APPROVED', c."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "isIndividual", "ucic", "panType", "panCardNumber", "aadhaarNumber", "primaryMobileNumber",
            "emailAddress", "riskCategory", "kycStatus", "kycDate", "lastRekycOn", "rekycDueOn", "branchId", "status", "createdAt", "isDeleted")
            VALUES (p_id, 1, v_ucic, 'PAN', v_pan, v_aadhaar, v_mobile, v_email, 'LOW', p_kyc, v_kyc_date, v_kyc_date,
            TIMESTAMP '2030-12-31 00:00:00', v_branch, 'APPROVED', SYSTIMESTAMP, 0);

        MERGE INTO "INDIVIDUAL_CUSTOMERS" i USING (SELECT p_id AS id FROM dual) s ON (i."customerDetails_Id" = s.id)
        WHEN MATCHED THEN UPDATE SET i."salutation" = p_salutation, i."firstName" = p_first, i."middleName" = p_middle, i."lastName" = p_last,
            i."gender" = p_gender, i."dateOfBirth" = p_dob, i."nationality" = 'Indian', i."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customerDetails_Id", "salutation", "firstName", "middleName", "lastName", "gender",
            "dateOfBirth", "nationality", "isDeleted")
            VALUES (v_row_id, p_id, p_salutation, p_first, p_middle, p_last, p_gender, p_dob, 'Indian', 0);

        MERGE INTO "CUSTOMER_ADDRESS_DETAILS" d USING (SELECT v_row_id AS id FROM dual) s ON (d."id" = s.id)
        WHEN MATCHED THEN UPDATE SET d."addressLine1" = p_address, d."addressLine2" = p_area, d."cityName" = 'Pune',
            d."stateName" = 'Maharashtra', d."countryName" = 'India', d."pincodeName" = p_pincode, d."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "addressLine1", "addressLine2", "cityName", "stateName", "countryName",
            "pincodeName", "createdAt", "isDeleted")
            VALUES (v_row_id, p_id, p_address, p_area, 'Pune', 'Maharashtra', 'India', p_pincode, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT" a USING (SELECT p_id AS id FROM dual) s ON (a."id" = s.id)
        WHEN MATCHED THEN UPDATE SET a."accountNumber" = v_acno, a."accountCode" = v_accode, a."branch_Id" = v_branch,
            a."scheme_Id" = v_scheme, a."generalLedger_Id" = v_gl_id, a."currentStatus" = 0, a."dateOfOpening" = p_opened,
            a."actualBalance" = p_balance, a."shadowBalance" = p_balance, a."ucic" = v_ucic, a."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "accountNumber", "accountCode", "branch_Id", "scheme_Id", "generalLedger_Id", "currentStatus",
            "dateOfOpening", "actualBalance", "shadowBalance", "ucic", "createdAt", "isDeleted")
            VALUES (p_id, v_acno, v_accode, v_branch, v_scheme, v_gl_id, 0, p_opened, p_balance, p_balance, v_ucic, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT_CUSTOMER" ac USING (SELECT p_id AS id FROM dual) s ON (ac."id" = s.id)
        WHEN MATCHED THEN UPDATE SET ac."customer_Id" = p_id, ac."account_Id" = p_id, ac."customerAccountRelationshipType" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "account_Id", "customerAccountRelationshipType") VALUES (p_id, p_id, p_id, 0);

        IF p_id = c_id THEN
            v_bal := p_balance;
        END IF;
        DBMS_OUTPUT.PUT_LINE('Customer ' || p_id || ': ' || p_salutation || ' ' || p_first || ' ' || p_middle || ' ' || p_last ||
            ', UCIC ' || v_ucic || ', account ' || v_acno || ', opened ' || p_opened || ', GL id ' || NVL(TO_CHAR(v_gl_id), 'none (scheme has no GL)'));
    END;

    -- Writes TRANSACTIONS, and FRM_TXN_24H too when the row is from the last 24 hours (that table holds only 24 hours;
    -- same mapping as FrmTxn24hPurgeJob). A trigger row is also queued as an API call, printed at the end.
    -- type 0 Credit / 1 Debit | mode 0 Cash, 1 Cheque, 4 NEFT, 5 RTGS, 6 IMPS, 7 UPI, 8 Card
    -- channel 0 Branch, 1 ATM, 3 Clearing, 4 EChannel, 6 POS | category 0 Withdrawal, 1 Deposit, 4 Transfer
    PROCEDURE txn(p_at DATE, p_type NUMBER, p_mode NUMBER, p_channel NUMBER, p_category NUMBER, p_amount NUMBER,
                  p_narration VARCHAR2, p_trigger BOOLEAN DEFAULT FALSE) IS
    BEGIN
        v_bal := v_bal + CASE p_type WHEN 0 THEN p_amount ELSE -p_amount END;
        INSERT INTO "TRANSACTIONS" ("id", "referenceNumber", "type", "category", "amount", "runningBalance", "status",
            "currency", "transactionDateTime", "valueDateTime", "narration", "channel", "modeOfTransaction",
            "account_Id", "customer_Id", "branch_Id", "isReversed", "isDeleted")
        VALUES (v_id, 'FLT' || v_id, p_type, p_category, p_amount, v_bal, 'SUCCESS', 'INR', p_at, p_at, p_narration,
            p_channel, p_mode, c_id, c_id, v_branch, 0, 0);

        IF p_at > v_now - 1 THEN
            INSERT INTO "FRM_TXN_24H" ("Id", "account_Id", "customer_Id", "transactionDateTime", "amount", "type",
                "modeOfTransaction", "channel", "category", "flags")
            VALUES (v_id, c_id, c_id, p_at, p_amount, CASE p_type WHEN 0 THEN 'Credit' ELSE 'Debit' END,
                CASE WHEN UPPER(p_narration) LIKE '%BY CASH%' THEN 0 ELSE p_mode END, p_channel, p_category, 0);
            v_n := v_n + 1;
        END IF;

        IF p_trigger THEN
            v_json := '{"transactionId":' || v_id || ',"referenceNumber":"FLT' || v_id || '","account_Id":' || c_id ||
                ',"customer_Id":' || c_id || ',"branch_Id":' || v_branch || ',"type":' || p_type ||
                ',"modeOfTransaction":' || p_mode || ',"channel":' || p_channel || ',"category":' || p_category ||
                ',"amount":' || p_amount ||
                ',"transactionDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"valueDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"narration":"' || p_narration || '"}';
            v_payloads := v_payloads || v_json || CHR(10);
            v_calls := v_calls || 'Invoke-RestMethod -Method Post -Uri ''' || v_url ||
                ''' -Headers @{Authorization=''Bearer live-test''} -ContentType ''application/json'' -Body ''' ||
                v_json || ''' | ConvertTo-Json -Depth 6' || CHR(10);
        END IF;
        v_id := v_id + 1;
    END;
BEGIN
    -- New ids every run: the next free block of 100 in this rule's own range, so rules never collide with each other,
    -- with real transactions, or with an earlier alert of this rule.
    SELECT GREATEST(
             NVL((SELECT MAX("id") FROM "TRANSACTIONS" WHERE "id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("Id") FROM "FRM_TXN_24H" WHERE "Id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("sourceRecordId") FROM "FRM_ALERT_GENERATED_FOR_DATA" WHERE "sourceRecordId" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1))
      INTO v_id FROM dual;
    v_id := (TRUNC(v_id / 100) + 1) * 100 + 1;
    IF v_id > c_id_from + 99900 THEN
        RAISE_APPLICATION_ERROR(-20002, 'Transaction id range of this rule is used up. Nothing changed.');
    END IF;

    setup(c_id, 'Mr', 'Mahesh', 'Dattatray', 'Patil', 'MALE', '1981-12-14',
          'Bungalow 3, Vrindavan Colony', 'Aundh', '411007', p_opened => '2016-09-26');
    FOR k IN REVERSE 1 .. 10 LOOP
        v_ts := v_now - k;
        txn(v_ts, 1, 4, 4, 4, 5000, 'NEFT DR FLT SPD');
    END LOOP;
    txn(v_now, 1, 6, 4, 4, 10000, 'IMPS DR FLT SPD');
    txn(v_now, 1, 4, 4, 4, 20000, 'NEFT DR FLT SPD', TRUE);

    UPDATE "ACCOUNT" SET "actualBalance" = v_bal, "shadowBalance" = v_bal WHERE "id" = c_id;

    COMMIT;

    DBMS_OUTPUT.PUT_LINE('A12.3: TRANSACTIONS written for customer/account ' || c_id || ' at ' || TO_CHAR(v_now, 'YYYY-MM-DD HH24:MI'));
    DBMS_OUTPUT.PUT_LINE('FRM_TXN_24H: ' || v_n || ' row(s) of the last 24 hours written, incl. the trigger. FrmTxn24hPurgeJob is not needed.');
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 1 - run cron job(s): FrmCustomerSummaryJob (normals step; RESET first if it already ran today)');
    DBMS_OUTPUT.PUT_LINE('STEP 2 - check the data:');
    DBMS_OUTPUT.PUT_LINE('  SELECT "avgDailyDebitAmount", "upiAvgDailyDebitAmount", "cashAvgDailyCreditAmount", "cardAvgPurchaseAmount" FROM "FRM_CUSTOMER_SUMMARY" WHERE "customer_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected 5000, null, null, null');
    DBMS_OUTPUT.PUT_LINE('  SELECT COUNT(*) FROM "FRM_TXN_24H" WHERE "customer_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected ' || v_n);
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 3 - send to the live API. Postman body with the exact id and time of this run (one line = one request):');
    DBMS_OUTPUT.PUT_LINE(v_payloads);
    DBMS_OUTPUT.PUT_LINE('or the same in PowerShell:');
    DBMS_OUTPUT.PUT_LINE(v_calls);
END;
/

/*
A14.3 Large card purchase vs average purchase
Rule key   : cardPurchaseTimesAveragePurchase
Parameters : ThresholdAmount = 10000
Condition  : >= 5   (test values, not bank thresholds)

1. Run this block.
2. Job: Customer summary job (FrmCustomerSummaryJob). If it already succeeded today, first run:
   DELETE FROM "FRM_JOB_STATE" WHERE "jobName" IN ('FrmCustomerSummaryJob.Normals', 'FrmCustomerSummaryJob.NormalHours');  COMMIT;
3. Send the body below in Postman, any time on the same day.
   POST http://localhost:5007/common/frm/live-alerts/evaluate-transaction   (header Authorization: Bearer live-test)
Expected   : alert. 25000 / 2000 average purchase = 12.5

POSTMAN BODY:
{
    "transactionId": 1600316001,
    "referenceNumber": "FLT1600316001",
    "account_Id": 316,
    "customer_Id": 316,
    "branch_Id": 201,
    "type": 1,
    "category": 0,
    "amount": 25000,
    "transactionDateTime": "2026-12-24T23:51:00",
    "valueDateTime": "2026-12-24T23:51:00",
    "modeOfTransaction": 8,
    "channel": 6,
    "narration": "POS PURCHASE FLT CRD"
}

The rows of this block are dated 23:50 of the day you run it, so the body (23:51) always matches.
On another day: change 2026-12-24 in the body to that day.
To raise another alert: run the block again and increase transactionId by 1 (an id that already raised an alert is ignored).
*/
DECLARE
    v_now    DATE          := TRUNC(SYSDATE) + 23/24 + 50/1440;   -- rows are dated 23:50 of today, so the fixed 23:51 body in the comment matches
    v_branch NUMBER        := 201;
    v_scheme NUMBER        := 2;
    v_url    VARCHAR2(200) := 'http://localhost:5007/common/frm/live-alerts/evaluate-transaction';
    c_id     CONSTANT NUMBER := 316;   -- customer id = account id of the customer that transacts
    v_id     NUMBER;
    v_bad    NUMBER;
    v_ts     DATE;
    v_slot   NUMBER;
    v_n      NUMBER := 0;   -- rows written to FRM_TXN_24H
    v_sum1   NUMBER;
    v_cnt1   NUMBER;
    v_sum2   NUMBER;
    v_cnt2   NUMBER;
    v_calls  VARCHAR2(32767);
    v_json   VARCHAR2(4000);
    v_payloads VARCHAR2(32767);
    c_id_from CONSTANT NUMBER := 1500000000 + c_id * 100000;   -- this rule's own transaction id range (100000 ids)
    v_bal    NUMBER := 0;   -- running balance of c_id

    -- Customer, name, address, account and link for id p_id. Also removes this customer's earlier test TRANSACTIONS and FRM_TXN_24H rows.
    -- UCIC = 8000000 + id. Account number = branch code + GL head (3) + account code (6), as the Data-Mapper builds it.
    -- PAN (ZZZP.), Aadhaar (starts with 1), email (example.com) and address are dummy values of valid length.
    PROCEDURE setup(p_id NUMBER, p_salutation VARCHAR2, p_first VARCHAR2, p_middle VARCHAR2, p_last VARCHAR2,
                    p_gender VARCHAR2, p_dob VARCHAR2, p_address VARCHAR2, p_area VARCHAR2, p_pincode VARCHAR2,
                    p_opened VARCHAR2 DEFAULT '2021-06-14', p_balance NUMBER DEFAULT 150000,
                    p_pan_missing BOOLEAN DEFAULT FALSE, p_kyc VARCHAR2 DEFAULT 'COMPLETED', p_mobile VARCHAR2 DEFAULT NULL) IS
        v_old_ucic VARCHAR2(20)  := 'FLTC' || TO_CHAR(p_id, 'FM0000');   -- UCIC written by the older version of these scripts
        v_ucic     VARCHAR2(20)  := TO_CHAR(8000000 + p_id);
        v_accode   VARCHAR2(20)  := TO_CHAR(900000 + p_id);
        v_mobile   VARCHAR2(10)  := NVL(p_mobile, '90000' || TO_CHAR(p_id, 'FM00000'));
        v_aadhaar  VARCHAR2(12)  := '1000' || TO_CHAR(p_id, 'FM00000000');
        v_email    VARCHAR2(100) := LOWER(p_first || '.' || p_last) || '@example.com';
        v_row_id   NUMBER        := 9800000 + p_id;                      -- id of the name and address rows
        v_pan      VARCHAR2(10);
        v_kyc_date DATE;
        v_br_code  VARCHAR2(20);
        v_gl_id    NUMBER;
        v_gl_head  VARCHAR2(20);
        v_acno     VARCHAR2(40);
    BEGIN
        IF NOT p_pan_missing THEN
            v_pan := 'ZZZP' || UPPER(SUBSTR(p_last, 1, 1)) || TO_CHAR(p_id, 'FM0000') || 'Z';
        END IF;
        IF p_kyc = 'COMPLETED' THEN
            v_kyc_date := TO_DATE(p_opened, 'YYYY-MM-DD');
        END IF;

        SELECT MAX(REGEXP_SUBSTR("code", '[0-9]+')) INTO v_br_code FROM "BRANCH" WHERE "id" = v_branch;
        SELECT MAX(g."id"), MAX(TO_CHAR(g."accountHead")) INTO v_gl_id, v_gl_head
          FROM "SCHEME" s JOIN "GENERAL_LEDGER" g ON g."id" = s."generalLedger_Id" WHERE s."id" = v_scheme;
        v_br_code := NVL(v_br_code, TO_CHAR(v_branch));
        v_gl_head := NVL(v_gl_head, TO_CHAR(v_scheme));
        v_acno := LPAD(v_br_code, GREATEST(LENGTH(v_br_code), 2), '0') || LPAD(v_gl_head, GREATEST(LENGTH(v_gl_head), 3), '0') || v_accode;

        SELECT COUNT(*) INTO v_bad FROM dual WHERE
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT_CUSTOMER" WHERE "id" = p_id AND (NVL("account_Id", -1) <> p_id OR NVL("customer_Id", -1) <> p_id)) OR
            EXISTS (SELECT 1 FROM "INDIVIDUAL_CUSTOMERS" WHERE "id" = v_row_id AND "customerDetails_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_ADDRESS_DETAILS" WHERE "id" = v_row_id AND "customer_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "ucic" = v_ucic AND "id" <> p_id) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "accountNumber" = v_acno AND "id" <> p_id);
        IF v_bad > 0 THEN
            RAISE_APPLICATION_ERROR(-20001, 'Id ' || p_id || ', UCIC ' || v_ucic || ' or account number ' || v_acno || ' belongs to another customer/account. Change the id. Nothing changed.');
        END IF;

        DELETE FROM "TRANSACTIONS" WHERE "customer_Id" = p_id AND "referenceNumber" LIKE 'FLT%';
        DELETE FROM "FRM_TXN_24H" WHERE "customer_Id" = p_id OR "account_Id" = p_id;

        MERGE INTO "CUSTOMER_DETAILS" c USING (SELECT p_id AS id FROM dual) s ON (c."id" = s.id)
        WHEN MATCHED THEN UPDATE SET c."isIndividual" = 1, c."ucic" = v_ucic, c."panType" = 'PAN', c."panCardNumber" = v_pan,
            c."aadhaarNumber" = v_aadhaar, c."primaryMobileNumber" = v_mobile, c."altMobileNumber" = NULL, c."emailAddress" = v_email,
            c."riskCategory" = 'LOW', c."kycStatus" = p_kyc, c."kycDate" = v_kyc_date, c."lastRekycOn" = v_kyc_date,
            c."rekycDueOn" = TIMESTAMP '2030-12-31 00:00:00', c."branchId" = v_branch, c."status" = 'APPROVED', c."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "isIndividual", "ucic", "panType", "panCardNumber", "aadhaarNumber", "primaryMobileNumber",
            "emailAddress", "riskCategory", "kycStatus", "kycDate", "lastRekycOn", "rekycDueOn", "branchId", "status", "createdAt", "isDeleted")
            VALUES (p_id, 1, v_ucic, 'PAN', v_pan, v_aadhaar, v_mobile, v_email, 'LOW', p_kyc, v_kyc_date, v_kyc_date,
            TIMESTAMP '2030-12-31 00:00:00', v_branch, 'APPROVED', SYSTIMESTAMP, 0);

        MERGE INTO "INDIVIDUAL_CUSTOMERS" i USING (SELECT p_id AS id FROM dual) s ON (i."customerDetails_Id" = s.id)
        WHEN MATCHED THEN UPDATE SET i."salutation" = p_salutation, i."firstName" = p_first, i."middleName" = p_middle, i."lastName" = p_last,
            i."gender" = p_gender, i."dateOfBirth" = p_dob, i."nationality" = 'Indian', i."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customerDetails_Id", "salutation", "firstName", "middleName", "lastName", "gender",
            "dateOfBirth", "nationality", "isDeleted")
            VALUES (v_row_id, p_id, p_salutation, p_first, p_middle, p_last, p_gender, p_dob, 'Indian', 0);

        MERGE INTO "CUSTOMER_ADDRESS_DETAILS" d USING (SELECT v_row_id AS id FROM dual) s ON (d."id" = s.id)
        WHEN MATCHED THEN UPDATE SET d."addressLine1" = p_address, d."addressLine2" = p_area, d."cityName" = 'Pune',
            d."stateName" = 'Maharashtra', d."countryName" = 'India', d."pincodeName" = p_pincode, d."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "addressLine1", "addressLine2", "cityName", "stateName", "countryName",
            "pincodeName", "createdAt", "isDeleted")
            VALUES (v_row_id, p_id, p_address, p_area, 'Pune', 'Maharashtra', 'India', p_pincode, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT" a USING (SELECT p_id AS id FROM dual) s ON (a."id" = s.id)
        WHEN MATCHED THEN UPDATE SET a."accountNumber" = v_acno, a."accountCode" = v_accode, a."branch_Id" = v_branch,
            a."scheme_Id" = v_scheme, a."generalLedger_Id" = v_gl_id, a."currentStatus" = 0, a."dateOfOpening" = p_opened,
            a."actualBalance" = p_balance, a."shadowBalance" = p_balance, a."ucic" = v_ucic, a."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "accountNumber", "accountCode", "branch_Id", "scheme_Id", "generalLedger_Id", "currentStatus",
            "dateOfOpening", "actualBalance", "shadowBalance", "ucic", "createdAt", "isDeleted")
            VALUES (p_id, v_acno, v_accode, v_branch, v_scheme, v_gl_id, 0, p_opened, p_balance, p_balance, v_ucic, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT_CUSTOMER" ac USING (SELECT p_id AS id FROM dual) s ON (ac."id" = s.id)
        WHEN MATCHED THEN UPDATE SET ac."customer_Id" = p_id, ac."account_Id" = p_id, ac."customerAccountRelationshipType" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "account_Id", "customerAccountRelationshipType") VALUES (p_id, p_id, p_id, 0);

        IF p_id = c_id THEN
            v_bal := p_balance;
        END IF;
        DBMS_OUTPUT.PUT_LINE('Customer ' || p_id || ': ' || p_salutation || ' ' || p_first || ' ' || p_middle || ' ' || p_last ||
            ', UCIC ' || v_ucic || ', account ' || v_acno || ', opened ' || p_opened || ', GL id ' || NVL(TO_CHAR(v_gl_id), 'none (scheme has no GL)'));
    END;

    -- Writes TRANSACTIONS, and FRM_TXN_24H too when the row is from the last 24 hours (that table holds only 24 hours;
    -- same mapping as FrmTxn24hPurgeJob). A trigger row is also queued as an API call, printed at the end.
    -- type 0 Credit / 1 Debit | mode 0 Cash, 1 Cheque, 4 NEFT, 5 RTGS, 6 IMPS, 7 UPI, 8 Card
    -- channel 0 Branch, 1 ATM, 3 Clearing, 4 EChannel, 6 POS | category 0 Withdrawal, 1 Deposit, 4 Transfer
    PROCEDURE txn(p_at DATE, p_type NUMBER, p_mode NUMBER, p_channel NUMBER, p_category NUMBER, p_amount NUMBER,
                  p_narration VARCHAR2, p_trigger BOOLEAN DEFAULT FALSE) IS
    BEGIN
        v_bal := v_bal + CASE p_type WHEN 0 THEN p_amount ELSE -p_amount END;
        INSERT INTO "TRANSACTIONS" ("id", "referenceNumber", "type", "category", "amount", "runningBalance", "status",
            "currency", "transactionDateTime", "valueDateTime", "narration", "channel", "modeOfTransaction",
            "account_Id", "customer_Id", "branch_Id", "isReversed", "isDeleted")
        VALUES (v_id, 'FLT' || v_id, p_type, p_category, p_amount, v_bal, 'SUCCESS', 'INR', p_at, p_at, p_narration,
            p_channel, p_mode, c_id, c_id, v_branch, 0, 0);

        IF p_at > v_now - 1 THEN
            INSERT INTO "FRM_TXN_24H" ("Id", "account_Id", "customer_Id", "transactionDateTime", "amount", "type",
                "modeOfTransaction", "channel", "category", "flags")
            VALUES (v_id, c_id, c_id, p_at, p_amount, CASE p_type WHEN 0 THEN 'Credit' ELSE 'Debit' END,
                CASE WHEN UPPER(p_narration) LIKE '%BY CASH%' THEN 0 ELSE p_mode END, p_channel, p_category, 0);
            v_n := v_n + 1;
        END IF;

        IF p_trigger THEN
            v_json := '{"transactionId":' || v_id || ',"referenceNumber":"FLT' || v_id || '","account_Id":' || c_id ||
                ',"customer_Id":' || c_id || ',"branch_Id":' || v_branch || ',"type":' || p_type ||
                ',"modeOfTransaction":' || p_mode || ',"channel":' || p_channel || ',"category":' || p_category ||
                ',"amount":' || p_amount ||
                ',"transactionDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"valueDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"narration":"' || p_narration || '"}';
            v_payloads := v_payloads || v_json || CHR(10);
            v_calls := v_calls || 'Invoke-RestMethod -Method Post -Uri ''' || v_url ||
                ''' -Headers @{Authorization=''Bearer live-test''} -ContentType ''application/json'' -Body ''' ||
                v_json || ''' | ConvertTo-Json -Depth 6' || CHR(10);
        END IF;
        v_id := v_id + 1;
    END;
BEGIN
    -- New ids every run: the next free block of 100 in this rule's own range, so rules never collide with each other,
    -- with real transactions, or with an earlier alert of this rule.
    SELECT GREATEST(
             NVL((SELECT MAX("id") FROM "TRANSACTIONS" WHERE "id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("Id") FROM "FRM_TXN_24H" WHERE "Id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("sourceRecordId") FROM "FRM_ALERT_GENERATED_FOR_DATA" WHERE "sourceRecordId" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1))
      INTO v_id FROM dual;
    v_id := (TRUNC(v_id / 100) + 1) * 100 + 1;
    IF v_id > c_id_from + 99900 THEN
        RAISE_APPLICATION_ERROR(-20002, 'Transaction id range of this rule is used up. Nothing changed.');
    END IF;

    setup(c_id, 'Ms', 'Neha', 'Vijay', 'Bhosale', 'FEMALE', '1994-02-06',
          'Flat 22, Silver Oak', 'Baner', '411045', p_opened => '2021-01-18');
    FOR k IN REVERSE 1 .. 10 LOOP
        v_ts := v_now - k;
        txn(v_ts, 1, 8, 6, 0, 2000, 'POS PURCHASE FLT CRD');
    END LOOP;
    txn(v_now, 1, 8, 6, 0, 25000, 'POS PURCHASE FLT CRD', TRUE);

    UPDATE "ACCOUNT" SET "actualBalance" = v_bal, "shadowBalance" = v_bal WHERE "id" = c_id;

    COMMIT;

    DBMS_OUTPUT.PUT_LINE('A14.3: TRANSACTIONS written for customer/account ' || c_id || ' at ' || TO_CHAR(v_now, 'YYYY-MM-DD HH24:MI'));
    DBMS_OUTPUT.PUT_LINE('FRM_TXN_24H: ' || v_n || ' row(s) of the last 24 hours written, incl. the trigger. FrmTxn24hPurgeJob is not needed.');
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 1 - run cron job(s): FrmCustomerSummaryJob (normals step; RESET first if it already ran today)');
    DBMS_OUTPUT.PUT_LINE('STEP 2 - check the data:');
    DBMS_OUTPUT.PUT_LINE('  SELECT "avgDailyDebitAmount", "upiAvgDailyDebitAmount", "cashAvgDailyCreditAmount", "cardAvgPurchaseAmount" FROM "FRM_CUSTOMER_SUMMARY" WHERE "customer_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected 2000, null, null, 2000');
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 3 - send to the live API. Postman body with the exact id and time of this run (one line = one request):');
    DBMS_OUTPUT.PUT_LINE(v_payloads);
    DBMS_OUTPUT.PUT_LINE('or the same in PowerShell:');
    DBMS_OUTPUT.PUT_LINE(v_calls);
END;
/

/*
A3.3 Shared mobile / PAN / Aadhaar
Rule key   : sharedIdentityDistinctUcicCount
Parameters : ThresholdAmount = 1000
Condition  : >= 2   (test values, not bank thresholds)

1. Run this block.
2. Job: Customer summary job (FrmCustomerSummaryJob)
3. Send the body below in Postman, any time on the same day.
   POST http://localhost:5007/common/frm/live-alerts/evaluate-transaction   (header Authorization: Bearer live-test)
Expected   : alert. 2 customers share one mobile = 2. It alerts again only when the count grows (raise v_holders)

POSTMAN BODY:
{
    "transactionId": 1600317001,
    "referenceNumber": "FLT1600317001",
    "account_Id": 317,
    "customer_Id": 317,
    "branch_Id": 201,
    "type": 1,
    "category": 4,
    "amount": 2000,
    "transactionDateTime": "2026-12-24T23:51:00",
    "valueDateTime": "2026-12-24T23:51:00",
    "modeOfTransaction": 7,
    "channel": 4,
    "narration": "UPI DR FLT SHR"
}

The rows of this block are dated 23:50 of the day you run it, so the body (23:51) always matches.
On another day: change 2026-12-24 in the body to that day.
To raise another alert: run the block again and increase transactionId by 1 (an id that already raised an alert is ignored).
*/
DECLARE
    v_now    DATE          := TRUNC(SYSDATE) + 23/24 + 50/1440;   -- rows are dated 23:50 of today, so the fixed 23:51 body in the comment matches
    v_branch NUMBER        := 201;
    v_scheme NUMBER        := 2;
    v_url    VARCHAR2(200) := 'http://localhost:5007/common/frm/live-alerts/evaluate-transaction';
    c_id     CONSTANT NUMBER := 317;   -- customer id = account id of the customer that transacts
    v_holders NUMBER := 2;   -- customers sharing the mobile, 2..5 (ids 317 .. 316 + v_holders)
    v_id     NUMBER;
    v_bad    NUMBER;
    v_ts     DATE;
    v_slot   NUMBER;
    v_n      NUMBER := 0;   -- rows written to FRM_TXN_24H
    v_sum1   NUMBER;
    v_cnt1   NUMBER;
    v_sum2   NUMBER;
    v_cnt2   NUMBER;
    v_calls  VARCHAR2(32767);
    v_json   VARCHAR2(4000);
    v_payloads VARCHAR2(32767);
    c_id_from CONSTANT NUMBER := 1500000000 + c_id * 100000;   -- this rule's own transaction id range (100000 ids)
    v_bal    NUMBER := 0;   -- running balance of c_id

    -- Customer, name, address, account and link for id p_id. Also removes this customer's earlier test TRANSACTIONS and FRM_TXN_24H rows.
    -- UCIC = 8000000 + id. Account number = branch code + GL head (3) + account code (6), as the Data-Mapper builds it.
    -- PAN (ZZZP.), Aadhaar (starts with 1), email (example.com) and address are dummy values of valid length.
    PROCEDURE setup(p_id NUMBER, p_salutation VARCHAR2, p_first VARCHAR2, p_middle VARCHAR2, p_last VARCHAR2,
                    p_gender VARCHAR2, p_dob VARCHAR2, p_address VARCHAR2, p_area VARCHAR2, p_pincode VARCHAR2,
                    p_opened VARCHAR2 DEFAULT '2021-06-14', p_balance NUMBER DEFAULT 150000,
                    p_pan_missing BOOLEAN DEFAULT FALSE, p_kyc VARCHAR2 DEFAULT 'COMPLETED', p_mobile VARCHAR2 DEFAULT NULL) IS
        v_old_ucic VARCHAR2(20)  := 'FLTC' || TO_CHAR(p_id, 'FM0000');   -- UCIC written by the older version of these scripts
        v_ucic     VARCHAR2(20)  := TO_CHAR(8000000 + p_id);
        v_accode   VARCHAR2(20)  := TO_CHAR(900000 + p_id);
        v_mobile   VARCHAR2(10)  := NVL(p_mobile, '90000' || TO_CHAR(p_id, 'FM00000'));
        v_aadhaar  VARCHAR2(12)  := '1000' || TO_CHAR(p_id, 'FM00000000');
        v_email    VARCHAR2(100) := LOWER(p_first || '.' || p_last) || '@example.com';
        v_row_id   NUMBER        := 9800000 + p_id;                      -- id of the name and address rows
        v_pan      VARCHAR2(10);
        v_kyc_date DATE;
        v_br_code  VARCHAR2(20);
        v_gl_id    NUMBER;
        v_gl_head  VARCHAR2(20);
        v_acno     VARCHAR2(40);
    BEGIN
        IF NOT p_pan_missing THEN
            v_pan := 'ZZZP' || UPPER(SUBSTR(p_last, 1, 1)) || TO_CHAR(p_id, 'FM0000') || 'Z';
        END IF;
        IF p_kyc = 'COMPLETED' THEN
            v_kyc_date := TO_DATE(p_opened, 'YYYY-MM-DD');
        END IF;

        SELECT MAX(REGEXP_SUBSTR("code", '[0-9]+')) INTO v_br_code FROM "BRANCH" WHERE "id" = v_branch;
        SELECT MAX(g."id"), MAX(TO_CHAR(g."accountHead")) INTO v_gl_id, v_gl_head
          FROM "SCHEME" s JOIN "GENERAL_LEDGER" g ON g."id" = s."generalLedger_Id" WHERE s."id" = v_scheme;
        v_br_code := NVL(v_br_code, TO_CHAR(v_branch));
        v_gl_head := NVL(v_gl_head, TO_CHAR(v_scheme));
        v_acno := LPAD(v_br_code, GREATEST(LENGTH(v_br_code), 2), '0') || LPAD(v_gl_head, GREATEST(LENGTH(v_gl_head), 3), '0') || v_accode;

        SELECT COUNT(*) INTO v_bad FROM dual WHERE
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT_CUSTOMER" WHERE "id" = p_id AND (NVL("account_Id", -1) <> p_id OR NVL("customer_Id", -1) <> p_id)) OR
            EXISTS (SELECT 1 FROM "INDIVIDUAL_CUSTOMERS" WHERE "id" = v_row_id AND "customerDetails_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_ADDRESS_DETAILS" WHERE "id" = v_row_id AND "customer_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "ucic" = v_ucic AND "id" <> p_id) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "accountNumber" = v_acno AND "id" <> p_id);
        IF v_bad > 0 THEN
            RAISE_APPLICATION_ERROR(-20001, 'Id ' || p_id || ', UCIC ' || v_ucic || ' or account number ' || v_acno || ' belongs to another customer/account. Change the id. Nothing changed.');
        END IF;

        DELETE FROM "TRANSACTIONS" WHERE "customer_Id" = p_id AND "referenceNumber" LIKE 'FLT%';
        DELETE FROM "FRM_TXN_24H" WHERE "customer_Id" = p_id OR "account_Id" = p_id;

        MERGE INTO "CUSTOMER_DETAILS" c USING (SELECT p_id AS id FROM dual) s ON (c."id" = s.id)
        WHEN MATCHED THEN UPDATE SET c."isIndividual" = 1, c."ucic" = v_ucic, c."panType" = 'PAN', c."panCardNumber" = v_pan,
            c."aadhaarNumber" = v_aadhaar, c."primaryMobileNumber" = v_mobile, c."altMobileNumber" = NULL, c."emailAddress" = v_email,
            c."riskCategory" = 'LOW', c."kycStatus" = p_kyc, c."kycDate" = v_kyc_date, c."lastRekycOn" = v_kyc_date,
            c."rekycDueOn" = TIMESTAMP '2030-12-31 00:00:00', c."branchId" = v_branch, c."status" = 'APPROVED', c."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "isIndividual", "ucic", "panType", "panCardNumber", "aadhaarNumber", "primaryMobileNumber",
            "emailAddress", "riskCategory", "kycStatus", "kycDate", "lastRekycOn", "rekycDueOn", "branchId", "status", "createdAt", "isDeleted")
            VALUES (p_id, 1, v_ucic, 'PAN', v_pan, v_aadhaar, v_mobile, v_email, 'LOW', p_kyc, v_kyc_date, v_kyc_date,
            TIMESTAMP '2030-12-31 00:00:00', v_branch, 'APPROVED', SYSTIMESTAMP, 0);

        MERGE INTO "INDIVIDUAL_CUSTOMERS" i USING (SELECT p_id AS id FROM dual) s ON (i."customerDetails_Id" = s.id)
        WHEN MATCHED THEN UPDATE SET i."salutation" = p_salutation, i."firstName" = p_first, i."middleName" = p_middle, i."lastName" = p_last,
            i."gender" = p_gender, i."dateOfBirth" = p_dob, i."nationality" = 'Indian', i."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customerDetails_Id", "salutation", "firstName", "middleName", "lastName", "gender",
            "dateOfBirth", "nationality", "isDeleted")
            VALUES (v_row_id, p_id, p_salutation, p_first, p_middle, p_last, p_gender, p_dob, 'Indian', 0);

        MERGE INTO "CUSTOMER_ADDRESS_DETAILS" d USING (SELECT v_row_id AS id FROM dual) s ON (d."id" = s.id)
        WHEN MATCHED THEN UPDATE SET d."addressLine1" = p_address, d."addressLine2" = p_area, d."cityName" = 'Pune',
            d."stateName" = 'Maharashtra', d."countryName" = 'India', d."pincodeName" = p_pincode, d."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "addressLine1", "addressLine2", "cityName", "stateName", "countryName",
            "pincodeName", "createdAt", "isDeleted")
            VALUES (v_row_id, p_id, p_address, p_area, 'Pune', 'Maharashtra', 'India', p_pincode, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT" a USING (SELECT p_id AS id FROM dual) s ON (a."id" = s.id)
        WHEN MATCHED THEN UPDATE SET a."accountNumber" = v_acno, a."accountCode" = v_accode, a."branch_Id" = v_branch,
            a."scheme_Id" = v_scheme, a."generalLedger_Id" = v_gl_id, a."currentStatus" = 0, a."dateOfOpening" = p_opened,
            a."actualBalance" = p_balance, a."shadowBalance" = p_balance, a."ucic" = v_ucic, a."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "accountNumber", "accountCode", "branch_Id", "scheme_Id", "generalLedger_Id", "currentStatus",
            "dateOfOpening", "actualBalance", "shadowBalance", "ucic", "createdAt", "isDeleted")
            VALUES (p_id, v_acno, v_accode, v_branch, v_scheme, v_gl_id, 0, p_opened, p_balance, p_balance, v_ucic, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT_CUSTOMER" ac USING (SELECT p_id AS id FROM dual) s ON (ac."id" = s.id)
        WHEN MATCHED THEN UPDATE SET ac."customer_Id" = p_id, ac."account_Id" = p_id, ac."customerAccountRelationshipType" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "account_Id", "customerAccountRelationshipType") VALUES (p_id, p_id, p_id, 0);

        IF p_id = c_id THEN
            v_bal := p_balance;
        END IF;
        DBMS_OUTPUT.PUT_LINE('Customer ' || p_id || ': ' || p_salutation || ' ' || p_first || ' ' || p_middle || ' ' || p_last ||
            ', UCIC ' || v_ucic || ', account ' || v_acno || ', opened ' || p_opened || ', GL id ' || NVL(TO_CHAR(v_gl_id), 'none (scheme has no GL)'));
    END;

    -- Writes TRANSACTIONS, and FRM_TXN_24H too when the row is from the last 24 hours (that table holds only 24 hours;
    -- same mapping as FrmTxn24hPurgeJob). A trigger row is also queued as an API call, printed at the end.
    -- type 0 Credit / 1 Debit | mode 0 Cash, 1 Cheque, 4 NEFT, 5 RTGS, 6 IMPS, 7 UPI, 8 Card
    -- channel 0 Branch, 1 ATM, 3 Clearing, 4 EChannel, 6 POS | category 0 Withdrawal, 1 Deposit, 4 Transfer
    PROCEDURE txn(p_at DATE, p_type NUMBER, p_mode NUMBER, p_channel NUMBER, p_category NUMBER, p_amount NUMBER,
                  p_narration VARCHAR2, p_trigger BOOLEAN DEFAULT FALSE) IS
    BEGIN
        v_bal := v_bal + CASE p_type WHEN 0 THEN p_amount ELSE -p_amount END;
        INSERT INTO "TRANSACTIONS" ("id", "referenceNumber", "type", "category", "amount", "runningBalance", "status",
            "currency", "transactionDateTime", "valueDateTime", "narration", "channel", "modeOfTransaction",
            "account_Id", "customer_Id", "branch_Id", "isReversed", "isDeleted")
        VALUES (v_id, 'FLT' || v_id, p_type, p_category, p_amount, v_bal, 'SUCCESS', 'INR', p_at, p_at, p_narration,
            p_channel, p_mode, c_id, c_id, v_branch, 0, 0);

        IF p_at > v_now - 1 THEN
            INSERT INTO "FRM_TXN_24H" ("Id", "account_Id", "customer_Id", "transactionDateTime", "amount", "type",
                "modeOfTransaction", "channel", "category", "flags")
            VALUES (v_id, c_id, c_id, p_at, p_amount, CASE p_type WHEN 0 THEN 'Credit' ELSE 'Debit' END,
                CASE WHEN UPPER(p_narration) LIKE '%BY CASH%' THEN 0 ELSE p_mode END, p_channel, p_category, 0);
            v_n := v_n + 1;
        END IF;

        IF p_trigger THEN
            v_json := '{"transactionId":' || v_id || ',"referenceNumber":"FLT' || v_id || '","account_Id":' || c_id ||
                ',"customer_Id":' || c_id || ',"branch_Id":' || v_branch || ',"type":' || p_type ||
                ',"modeOfTransaction":' || p_mode || ',"channel":' || p_channel || ',"category":' || p_category ||
                ',"amount":' || p_amount ||
                ',"transactionDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"valueDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"narration":"' || p_narration || '"}';
            v_payloads := v_payloads || v_json || CHR(10);
            v_calls := v_calls || 'Invoke-RestMethod -Method Post -Uri ''' || v_url ||
                ''' -Headers @{Authorization=''Bearer live-test''} -ContentType ''application/json'' -Body ''' ||
                v_json || ''' | ConvertTo-Json -Depth 6' || CHR(10);
        END IF;
        v_id := v_id + 1;
    END;
BEGIN
    -- New ids every run: the next free block of 100 in this rule's own range, so rules never collide with each other,
    -- with real transactions, or with an earlier alert of this rule.
    SELECT GREATEST(
             NVL((SELECT MAX("id") FROM "TRANSACTIONS" WHERE "id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("Id") FROM "FRM_TXN_24H" WHERE "Id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("sourceRecordId") FROM "FRM_ALERT_GENERATED_FOR_DATA" WHERE "sourceRecordId" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1))
      INTO v_id FROM dual;
    v_id := (TRUNC(v_id / 100) + 1) * 100 + 1;
    IF v_id > c_id_from + 99900 THEN
        RAISE_APPLICATION_ERROR(-20002, 'Transaction id range of this rule is used up. Nothing changed.');
    END IF;

    IF v_holders NOT BETWEEN 2 AND 5 THEN
        RAISE_APPLICATION_ERROR(-20003, 'v_holders must be 2..5. Nothing changed.');
    END IF;
    -- The first v_holders customers share mobile 9812345670; the others get their own number.
    setup(317, 'Mr', 'Rohan', 'Ashok', 'Chavan', 'MALE', '1991-05-27',
          'Flat 6, Om Sai Apartments', 'Warje', '411058', p_opened => '2020-10-12', p_mobile => '9812345670');
    setup(318, 'Mrs', 'Kavita', 'Rohan', 'Sawant', 'FEMALE', '1993-10-03',
          'Flat 9, Om Sai Apartments', 'Warje', '411058', p_opened => '2020-12-07', p_mobile => '9812345670');
    setup(319, 'Mr', 'Nilesh', 'Shankar', 'Mane', 'MALE', '1987-01-31',
          'House 14, Ram Nagar', 'Kondhwa', '411048', p_opened => '2019-04-22', p_mobile => CASE WHEN v_holders >= 3 THEN '9812345670' END);
    setup(320, 'Mrs', 'Anjali', 'Sachin', 'Kale', 'FEMALE', '1985-07-20',
          'Flat 2, Swapna Nagari', 'Katraj', '411046', p_opened => '2018-07-16', p_mobile => CASE WHEN v_holders >= 4 THEN '9812345670' END);
    setup(321, 'Mr', 'Omkar', 'Dilip', 'Salunkhe', 'MALE', '1996-12-09',
          'Flat 18, Sun City', 'Sinhagad Road', '411051', p_opened => '2022-03-28', p_mobile => CASE WHEN v_holders >= 5 THEN '9812345670' END);
    txn(v_now, 1, 7, 4, 4, 2000, 'UPI DR FLT SHR', TRUE);

    UPDATE "ACCOUNT" SET "actualBalance" = v_bal, "shadowBalance" = v_bal WHERE "id" = c_id;

    COMMIT;

    DBMS_OUTPUT.PUT_LINE('A3.3: TRANSACTIONS written for customer/account ' || c_id || ' at ' || TO_CHAR(v_now, 'YYYY-MM-DD HH24:MI'));
    DBMS_OUTPUT.PUT_LINE('FRM_TXN_24H: ' || v_n || ' row(s) of the last 24 hours written, incl. the trigger. FrmTxn24hPurgeJob is not needed.');
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 1 - run cron job(s): FrmCustomerSummaryJob (shared identity step, full rebuild every run)');
    DBMS_OUTPUT.PUT_LINE('STEP 2 - check the data:');
    DBMS_OUTPUT.PUT_LINE('  SELECT "customer_Id", "sharedMobileUcicCount", "sharedIdentityCustomers" FROM "FRM_CUSTOMER_SUMMARY" WHERE "customer_Id" BETWEEN 317 AND 321;');
    DBMS_OUTPUT.PUT_LINE('    expected sharedMobileUcicCount = ' || v_holders || ' for 317 .. ' || (316 + v_holders) || ', others null');
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 3 - send to the live API. Postman body with the exact id and time of this run (one line = one request):');
    DBMS_OUTPUT.PUT_LINE(v_payloads);
    DBMS_OUTPUT.PUT_LINE('or the same in PowerShell:');
    DBMS_OUTPUT.PUT_LINE(v_calls);
END;
/

/*
A4.2 — Large digital payment at odd hours
Rule key   : largeDigitalPaymentAtOddHoursLive
Parameters : none
Condition  : >= 50000   (test values, not bank thresholds)

1. Run this block.
2. Job: Customer summary job (FrmCustomerSummaryJob). If it already succeeded today, first run:
   DELETE FROM "FRM_JOB_STATE" WHERE "jobName" IN ('FrmCustomerSummaryJob.Normals', 'FrmCustomerSummaryJob.NormalHours');  COMMIT;
3. Send the body below in Postman, any time on the same day.
   POST http://localhost:5007/common/frm/live-alerts/evaluate-transaction   (header Authorization: Bearer live-test)
Expected   : alert. 60000 paid at 23:51, outside normal hours (normal = 03:50 to 03:54)

POSTMAN BODY:
{
    "transactionId": 1600402001,
    "referenceNumber": "FLT1600402001",
    "account_Id": 402,
    "customer_Id": 402,
    "branch_Id": 201,
    "type": 1,
    "category": 4,
    "amount": 60000,
    "transactionDateTime": "2026-12-24T23:51:00",
    "valueDateTime": "2026-12-24T23:51:00",
    "modeOfTransaction": 7,
    "channel": 4,
    "narration": "UPI DR FLT ODH"
}

The rows of this block are dated 23:50 of the day you run it, so the body (23:51) always matches.
On another day: change 2026-12-24 in the body to that day.
To raise another alert: run the block again and increase transactionId by 1 (an id that already raised an alert is ignored).
*/
DECLARE
    v_now    DATE          := TRUNC(SYSDATE) + 23/24 + 50/1440;   -- rows are dated 23:50 of today, so the fixed 23:51 body in the comment matches
    v_branch NUMBER        := 201;
    v_scheme NUMBER        := 2;
    v_url    VARCHAR2(200) := 'http://localhost:5007/common/frm/live-alerts/evaluate-transaction';
    c_id     CONSTANT NUMBER := 402;   -- customer id = account id of the customer that transacts
    v_id     NUMBER;
    v_bad    NUMBER;
    v_ts     DATE;
    v_slot   NUMBER;
    v_n      NUMBER := 0;   -- rows written to FRM_TXN_24H
    v_sum1   NUMBER;
    v_cnt1   NUMBER;
    v_sum2   NUMBER;
    v_cnt2   NUMBER;
    v_calls  VARCHAR2(32767);
    v_json   VARCHAR2(4000);
    v_payloads VARCHAR2(32767);
    c_id_from CONSTANT NUMBER := 1500000000 + c_id * 100000;   -- this rule's own transaction id range (100000 ids)
    v_bal    NUMBER := 0;   -- running balance of c_id

    -- Customer, name, address, account and link for id p_id. Also removes this customer's earlier test TRANSACTIONS and FRM_TXN_24H rows.
    -- UCIC = 8000000 + id. Account number = branch code + GL head (3) + account code (6), as the Data-Mapper builds it.
    -- PAN (ZZZP.), Aadhaar (starts with 1), email (example.com) and address are dummy values of valid length.
    PROCEDURE setup(p_id NUMBER, p_salutation VARCHAR2, p_first VARCHAR2, p_middle VARCHAR2, p_last VARCHAR2,
                    p_gender VARCHAR2, p_dob VARCHAR2, p_address VARCHAR2, p_area VARCHAR2, p_pincode VARCHAR2,
                    p_opened VARCHAR2 DEFAULT '2021-06-14', p_balance NUMBER DEFAULT 150000,
                    p_pan_missing BOOLEAN DEFAULT FALSE, p_kyc VARCHAR2 DEFAULT 'COMPLETED', p_mobile VARCHAR2 DEFAULT NULL) IS
        v_old_ucic VARCHAR2(20)  := 'FLTC' || TO_CHAR(p_id, 'FM0000');   -- UCIC written by the older version of these scripts
        v_ucic     VARCHAR2(20)  := TO_CHAR(8000000 + p_id);
        v_accode   VARCHAR2(20)  := TO_CHAR(900000 + p_id);
        v_mobile   VARCHAR2(10)  := NVL(p_mobile, '90000' || TO_CHAR(p_id, 'FM00000'));
        v_aadhaar  VARCHAR2(12)  := '1000' || TO_CHAR(p_id, 'FM00000000');
        v_email    VARCHAR2(100) := LOWER(p_first || '.' || p_last) || '@example.com';
        v_row_id   NUMBER        := 9800000 + p_id;                      -- id of the name and address rows
        v_pan      VARCHAR2(10);
        v_kyc_date DATE;
        v_br_code  VARCHAR2(20);
        v_gl_id    NUMBER;
        v_gl_head  VARCHAR2(20);
        v_acno     VARCHAR2(40);
    BEGIN
        IF NOT p_pan_missing THEN
            v_pan := 'ZZZP' || UPPER(SUBSTR(p_last, 1, 1)) || TO_CHAR(p_id, 'FM0000') || 'Z';
        END IF;
        IF p_kyc = 'COMPLETED' THEN
            v_kyc_date := TO_DATE(p_opened, 'YYYY-MM-DD');
        END IF;

        SELECT MAX(REGEXP_SUBSTR("code", '[0-9]+')) INTO v_br_code FROM "BRANCH" WHERE "id" = v_branch;
        SELECT MAX(g."id"), MAX(TO_CHAR(g."accountHead")) INTO v_gl_id, v_gl_head
          FROM "SCHEME" s JOIN "GENERAL_LEDGER" g ON g."id" = s."generalLedger_Id" WHERE s."id" = v_scheme;
        v_br_code := NVL(v_br_code, TO_CHAR(v_branch));
        v_gl_head := NVL(v_gl_head, TO_CHAR(v_scheme));
        v_acno := LPAD(v_br_code, GREATEST(LENGTH(v_br_code), 2), '0') || LPAD(v_gl_head, GREATEST(LENGTH(v_gl_head), 3), '0') || v_accode;

        SELECT COUNT(*) INTO v_bad FROM dual WHERE
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT_CUSTOMER" WHERE "id" = p_id AND (NVL("account_Id", -1) <> p_id OR NVL("customer_Id", -1) <> p_id)) OR
            EXISTS (SELECT 1 FROM "INDIVIDUAL_CUSTOMERS" WHERE "id" = v_row_id AND "customerDetails_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_ADDRESS_DETAILS" WHERE "id" = v_row_id AND "customer_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "ucic" = v_ucic AND "id" <> p_id) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "accountNumber" = v_acno AND "id" <> p_id);
        IF v_bad > 0 THEN
            RAISE_APPLICATION_ERROR(-20001, 'Id ' || p_id || ', UCIC ' || v_ucic || ' or account number ' || v_acno || ' belongs to another customer/account. Change the id. Nothing changed.');
        END IF;

        DELETE FROM "TRANSACTIONS" WHERE "customer_Id" = p_id AND "referenceNumber" LIKE 'FLT%';
        DELETE FROM "FRM_TXN_24H" WHERE "customer_Id" = p_id OR "account_Id" = p_id;

        MERGE INTO "CUSTOMER_DETAILS" c USING (SELECT p_id AS id FROM dual) s ON (c."id" = s.id)
        WHEN MATCHED THEN UPDATE SET c."isIndividual" = 1, c."ucic" = v_ucic, c."panType" = 'PAN', c."panCardNumber" = v_pan,
            c."aadhaarNumber" = v_aadhaar, c."primaryMobileNumber" = v_mobile, c."altMobileNumber" = NULL, c."emailAddress" = v_email,
            c."riskCategory" = 'LOW', c."kycStatus" = p_kyc, c."kycDate" = v_kyc_date, c."lastRekycOn" = v_kyc_date,
            c."rekycDueOn" = TIMESTAMP '2030-12-31 00:00:00', c."branchId" = v_branch, c."status" = 'APPROVED', c."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "isIndividual", "ucic", "panType", "panCardNumber", "aadhaarNumber", "primaryMobileNumber",
            "emailAddress", "riskCategory", "kycStatus", "kycDate", "lastRekycOn", "rekycDueOn", "branchId", "status", "createdAt", "isDeleted")
            VALUES (p_id, 1, v_ucic, 'PAN', v_pan, v_aadhaar, v_mobile, v_email, 'LOW', p_kyc, v_kyc_date, v_kyc_date,
            TIMESTAMP '2030-12-31 00:00:00', v_branch, 'APPROVED', SYSTIMESTAMP, 0);

        MERGE INTO "INDIVIDUAL_CUSTOMERS" i USING (SELECT p_id AS id FROM dual) s ON (i."customerDetails_Id" = s.id)
        WHEN MATCHED THEN UPDATE SET i."salutation" = p_salutation, i."firstName" = p_first, i."middleName" = p_middle, i."lastName" = p_last,
            i."gender" = p_gender, i."dateOfBirth" = p_dob, i."nationality" = 'Indian', i."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customerDetails_Id", "salutation", "firstName", "middleName", "lastName", "gender",
            "dateOfBirth", "nationality", "isDeleted")
            VALUES (v_row_id, p_id, p_salutation, p_first, p_middle, p_last, p_gender, p_dob, 'Indian', 0);

        MERGE INTO "CUSTOMER_ADDRESS_DETAILS" d USING (SELECT v_row_id AS id FROM dual) s ON (d."id" = s.id)
        WHEN MATCHED THEN UPDATE SET d."addressLine1" = p_address, d."addressLine2" = p_area, d."cityName" = 'Pune',
            d."stateName" = 'Maharashtra', d."countryName" = 'India', d."pincodeName" = p_pincode, d."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "addressLine1", "addressLine2", "cityName", "stateName", "countryName",
            "pincodeName", "createdAt", "isDeleted")
            VALUES (v_row_id, p_id, p_address, p_area, 'Pune', 'Maharashtra', 'India', p_pincode, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT" a USING (SELECT p_id AS id FROM dual) s ON (a."id" = s.id)
        WHEN MATCHED THEN UPDATE SET a."accountNumber" = v_acno, a."accountCode" = v_accode, a."branch_Id" = v_branch,
            a."scheme_Id" = v_scheme, a."generalLedger_Id" = v_gl_id, a."currentStatus" = 0, a."dateOfOpening" = p_opened,
            a."actualBalance" = p_balance, a."shadowBalance" = p_balance, a."ucic" = v_ucic, a."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "accountNumber", "accountCode", "branch_Id", "scheme_Id", "generalLedger_Id", "currentStatus",
            "dateOfOpening", "actualBalance", "shadowBalance", "ucic", "createdAt", "isDeleted")
            VALUES (p_id, v_acno, v_accode, v_branch, v_scheme, v_gl_id, 0, p_opened, p_balance, p_balance, v_ucic, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT_CUSTOMER" ac USING (SELECT p_id AS id FROM dual) s ON (ac."id" = s.id)
        WHEN MATCHED THEN UPDATE SET ac."customer_Id" = p_id, ac."account_Id" = p_id, ac."customerAccountRelationshipType" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "account_Id", "customerAccountRelationshipType") VALUES (p_id, p_id, p_id, 0);

        IF p_id = c_id THEN
            v_bal := p_balance;
        END IF;
        DBMS_OUTPUT.PUT_LINE('Customer ' || p_id || ': ' || p_salutation || ' ' || p_first || ' ' || p_middle || ' ' || p_last ||
            ', UCIC ' || v_ucic || ', account ' || v_acno || ', opened ' || p_opened || ', GL id ' || NVL(TO_CHAR(v_gl_id), 'none (scheme has no GL)'));
    END;

    -- Writes TRANSACTIONS, and FRM_TXN_24H too when the row is from the last 24 hours (that table holds only 24 hours;
    -- same mapping as FrmTxn24hPurgeJob). A trigger row is also queued as an API call, printed at the end.
    -- type 0 Credit / 1 Debit | mode 0 Cash, 1 Cheque, 4 NEFT, 5 RTGS, 6 IMPS, 7 UPI, 8 Card
    -- channel 0 Branch, 1 ATM, 3 Clearing, 4 EChannel, 6 POS | category 0 Withdrawal, 1 Deposit, 4 Transfer
    PROCEDURE txn(p_at DATE, p_type NUMBER, p_mode NUMBER, p_channel NUMBER, p_category NUMBER, p_amount NUMBER,
                  p_narration VARCHAR2, p_trigger BOOLEAN DEFAULT FALSE) IS
    BEGIN
        v_bal := v_bal + CASE p_type WHEN 0 THEN p_amount ELSE -p_amount END;
        INSERT INTO "TRANSACTIONS" ("id", "referenceNumber", "type", "category", "amount", "runningBalance", "status",
            "currency", "transactionDateTime", "valueDateTime", "narration", "channel", "modeOfTransaction",
            "account_Id", "customer_Id", "branch_Id", "isReversed", "isDeleted")
        VALUES (v_id, 'FLT' || v_id, p_type, p_category, p_amount, v_bal, 'SUCCESS', 'INR', p_at, p_at, p_narration,
            p_channel, p_mode, c_id, c_id, v_branch, 0, 0);

        IF p_at > v_now - 1 THEN
            INSERT INTO "FRM_TXN_24H" ("Id", "account_Id", "customer_Id", "transactionDateTime", "amount", "type",
                "modeOfTransaction", "channel", "category", "flags")
            VALUES (v_id, c_id, c_id, p_at, p_amount, CASE p_type WHEN 0 THEN 'Credit' ELSE 'Debit' END,
                CASE WHEN UPPER(p_narration) LIKE '%BY CASH%' THEN 0 ELSE p_mode END, p_channel, p_category, 0);
            v_n := v_n + 1;
        END IF;

        IF p_trigger THEN
            v_json := '{"transactionId":' || v_id || ',"referenceNumber":"FLT' || v_id || '","account_Id":' || c_id ||
                ',"customer_Id":' || c_id || ',"branch_Id":' || v_branch || ',"type":' || p_type ||
                ',"modeOfTransaction":' || p_mode || ',"channel":' || p_channel || ',"category":' || p_category ||
                ',"amount":' || p_amount ||
                ',"transactionDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"valueDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"narration":"' || p_narration || '"}';
            v_payloads := v_payloads || v_json || CHR(10);
            v_calls := v_calls || 'Invoke-RestMethod -Method Post -Uri ''' || v_url ||
                ''' -Headers @{Authorization=''Bearer live-test''} -ContentType ''application/json'' -Body ''' ||
                v_json || ''' | ConvertTo-Json -Depth 6' || CHR(10);
        END IF;
        v_id := v_id + 1;
    END;
BEGIN
    -- New ids every run: the next free block of 100 in this rule's own range, so rules never collide with each other,
    -- with real transactions, or with an earlier alert of this rule.
    SELECT GREATEST(
             NVL((SELECT MAX("id") FROM "TRANSACTIONS" WHERE "id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("Id") FROM "FRM_TXN_24H" WHERE "Id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("sourceRecordId") FROM "FRM_ALERT_GENERATED_FOR_DATA" WHERE "sourceRecordId" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1))
      INTO v_id FROM dual;
    v_id := (TRUNC(v_id / 100) + 1) * 100 + 1;
    IF v_id > c_id_from + 99900 THEN
        RAISE_APPLICATION_ERROR(-20002, 'Transaction id range of this rule is used up. Nothing changed.');
    END IF;

    setup(c_id, 'Mr', 'Rahul', 'Suresh', 'Kulkarni', 'MALE', '1986-04-12',
          'Flat 12, Shanti Niwas', 'Kothrud', '411038', p_opened => '2019-08-05');
    -- Normal hours history: 10 past days, one credit a day in the 5-minute slot 4 hours from now. The job's 10th-90th
    -- percentile then gives exactly that slot, so the current time is outside normal hours.
    v_slot := TRUNC(((v_now + 4/24) - TRUNC(v_now + 4/24)) * 288 + 0.000001);
    FOR k IN REVERSE 1 .. 10 LOOP
        v_ts := TRUNC(v_now) - k + NUMTODSINTERVAL(v_slot * 5, 'MINUTE');
        txn(v_ts, 0, 4, 4, 4, 5000, 'NEFT CR FLT');
    END LOOP;
    txn(v_now, 1, 7, 4, 4, 60000, 'UPI DR FLT ODH', TRUE);

    UPDATE "ACCOUNT" SET "actualBalance" = v_bal, "shadowBalance" = v_bal WHERE "id" = c_id;

    COMMIT;

    DBMS_OUTPUT.PUT_LINE('A4.2: TRANSACTIONS written for customer/account ' || c_id || ' at ' || TO_CHAR(v_now, 'YYYY-MM-DD HH24:MI'));
    DBMS_OUTPUT.PUT_LINE('FRM_TXN_24H: ' || v_n || ' row(s) of the last 24 hours written, incl. the trigger. FrmTxn24hPurgeJob is not needed.');
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 1 - run cron job(s): FrmCustomerSummaryJob (normal hours step; needs the RESET block if it already ran today)');
    DBMS_OUTPUT.PUT_LINE('STEP 2 - check the data:');
    DBMS_OUTPUT.PUT_LINE('  SELECT "normalTxnStartTime", "normalTxnEndTime" FROM "FRM_CUSTOMER_SUMMARY" WHERE "customer_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected ' || TO_CHAR(TRUNC(v_now) + NUMTODSINTERVAL(v_slot * 5, 'MINUTE'), 'HH24:MI:SS') || ' / ' || TO_CHAR(TRUNC(v_now) + NUMTODSINTERVAL(v_slot * 5 + 4, 'MINUTE') + NUMTODSINTERVAL(59, 'SECOND'), 'HH24:MI:SS'));
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 3 - send to the live API. Postman body with the exact id and time of this run (one line = one request):');
    DBMS_OUTPUT.PUT_LINE(v_payloads);
    DBMS_OUTPUT.PUT_LINE('or the same in PowerShell:');
    DBMS_OUTPUT.PUT_LINE(v_calls);
END;
/

/*
B6.5 Transactions outside normal hours
Rule key   : transactionsOutsideNormalHoursTodayLive
Parameters : none
Condition  : >= 3   (test values, not bank thresholds)

1. Run this block.
2. Job: Customer summary job (FrmCustomerSummaryJob). If it already succeeded today, first run:
   DELETE FROM "FRM_JOB_STATE" WHERE "jobName" IN ('FrmCustomerSummaryJob.Normals', 'FrmCustomerSummaryJob.NormalHours');  COMMIT;
3. Send the body below in Postman, any time on the same day.
   POST http://localhost:5007/common/frm/live-alerts/evaluate-transaction   (header Authorization: Bearer live-test)
Expected   : alert. 3 + 1 transactions outside normal hours = 4

POSTMAN BODY:
{
    "transactionId": 1600403001,
    "referenceNumber": "FLT1600403001",
    "account_Id": 403,
    "customer_Id": 403,
    "branch_Id": 201,
    "type": 1,
    "category": 4,
    "amount": 500,
    "transactionDateTime": "2026-12-24T23:51:00",
    "valueDateTime": "2026-12-24T23:51:00",
    "modeOfTransaction": 7,
    "channel": 4,
    "narration": "UPI DR FLT OUT"
}

The rows of this block are dated 23:50 of the day you run it, so the body (23:51) always matches.
On another day: change 2026-12-24 in the body to that day.
To raise another alert: run the block again and increase transactionId by 1 (an id that already raised an alert is ignored).
*/
DECLARE
    v_now    DATE          := TRUNC(SYSDATE) + 23/24 + 50/1440;   -- rows are dated 23:50 of today, so the fixed 23:51 body in the comment matches
    v_branch NUMBER        := 201;
    v_scheme NUMBER        := 2;
    v_url    VARCHAR2(200) := 'http://localhost:5007/common/frm/live-alerts/evaluate-transaction';
    c_id     CONSTANT NUMBER := 403;   -- customer id = account id of the customer that transacts
    v_id     NUMBER;
    v_bad    NUMBER;
    v_ts     DATE;
    v_slot   NUMBER;
    v_n      NUMBER := 0;   -- rows written to FRM_TXN_24H
    v_sum1   NUMBER;
    v_cnt1   NUMBER;
    v_sum2   NUMBER;
    v_cnt2   NUMBER;
    v_calls  VARCHAR2(32767);
    v_json   VARCHAR2(4000);
    v_payloads VARCHAR2(32767);
    c_id_from CONSTANT NUMBER := 1500000000 + c_id * 100000;   -- this rule's own transaction id range (100000 ids)
    v_bal    NUMBER := 0;   -- running balance of c_id

    -- Customer, name, address, account and link for id p_id. Also removes this customer's earlier test TRANSACTIONS and FRM_TXN_24H rows.
    -- UCIC = 8000000 + id. Account number = branch code + GL head (3) + account code (6), as the Data-Mapper builds it.
    -- PAN (ZZZP.), Aadhaar (starts with 1), email (example.com) and address are dummy values of valid length.
    PROCEDURE setup(p_id NUMBER, p_salutation VARCHAR2, p_first VARCHAR2, p_middle VARCHAR2, p_last VARCHAR2,
                    p_gender VARCHAR2, p_dob VARCHAR2, p_address VARCHAR2, p_area VARCHAR2, p_pincode VARCHAR2,
                    p_opened VARCHAR2 DEFAULT '2021-06-14', p_balance NUMBER DEFAULT 150000,
                    p_pan_missing BOOLEAN DEFAULT FALSE, p_kyc VARCHAR2 DEFAULT 'COMPLETED', p_mobile VARCHAR2 DEFAULT NULL) IS
        v_old_ucic VARCHAR2(20)  := 'FLTC' || TO_CHAR(p_id, 'FM0000');   -- UCIC written by the older version of these scripts
        v_ucic     VARCHAR2(20)  := TO_CHAR(8000000 + p_id);
        v_accode   VARCHAR2(20)  := TO_CHAR(900000 + p_id);
        v_mobile   VARCHAR2(10)  := NVL(p_mobile, '90000' || TO_CHAR(p_id, 'FM00000'));
        v_aadhaar  VARCHAR2(12)  := '1000' || TO_CHAR(p_id, 'FM00000000');
        v_email    VARCHAR2(100) := LOWER(p_first || '.' || p_last) || '@example.com';
        v_row_id   NUMBER        := 9800000 + p_id;                      -- id of the name and address rows
        v_pan      VARCHAR2(10);
        v_kyc_date DATE;
        v_br_code  VARCHAR2(20);
        v_gl_id    NUMBER;
        v_gl_head  VARCHAR2(20);
        v_acno     VARCHAR2(40);
    BEGIN
        IF NOT p_pan_missing THEN
            v_pan := 'ZZZP' || UPPER(SUBSTR(p_last, 1, 1)) || TO_CHAR(p_id, 'FM0000') || 'Z';
        END IF;
        IF p_kyc = 'COMPLETED' THEN
            v_kyc_date := TO_DATE(p_opened, 'YYYY-MM-DD');
        END IF;

        SELECT MAX(REGEXP_SUBSTR("code", '[0-9]+')) INTO v_br_code FROM "BRANCH" WHERE "id" = v_branch;
        SELECT MAX(g."id"), MAX(TO_CHAR(g."accountHead")) INTO v_gl_id, v_gl_head
          FROM "SCHEME" s JOIN "GENERAL_LEDGER" g ON g."id" = s."generalLedger_Id" WHERE s."id" = v_scheme;
        v_br_code := NVL(v_br_code, TO_CHAR(v_branch));
        v_gl_head := NVL(v_gl_head, TO_CHAR(v_scheme));
        v_acno := LPAD(v_br_code, GREATEST(LENGTH(v_br_code), 2), '0') || LPAD(v_gl_head, GREATEST(LENGTH(v_gl_head), 3), '0') || v_accode;

        SELECT COUNT(*) INTO v_bad FROM dual WHERE
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT_CUSTOMER" WHERE "id" = p_id AND (NVL("account_Id", -1) <> p_id OR NVL("customer_Id", -1) <> p_id)) OR
            EXISTS (SELECT 1 FROM "INDIVIDUAL_CUSTOMERS" WHERE "id" = v_row_id AND "customerDetails_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_ADDRESS_DETAILS" WHERE "id" = v_row_id AND "customer_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "ucic" = v_ucic AND "id" <> p_id) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "accountNumber" = v_acno AND "id" <> p_id);
        IF v_bad > 0 THEN
            RAISE_APPLICATION_ERROR(-20001, 'Id ' || p_id || ', UCIC ' || v_ucic || ' or account number ' || v_acno || ' belongs to another customer/account. Change the id. Nothing changed.');
        END IF;

        DELETE FROM "TRANSACTIONS" WHERE "customer_Id" = p_id AND "referenceNumber" LIKE 'FLT%';
        DELETE FROM "FRM_TXN_24H" WHERE "customer_Id" = p_id OR "account_Id" = p_id;

        MERGE INTO "CUSTOMER_DETAILS" c USING (SELECT p_id AS id FROM dual) s ON (c."id" = s.id)
        WHEN MATCHED THEN UPDATE SET c."isIndividual" = 1, c."ucic" = v_ucic, c."panType" = 'PAN', c."panCardNumber" = v_pan,
            c."aadhaarNumber" = v_aadhaar, c."primaryMobileNumber" = v_mobile, c."altMobileNumber" = NULL, c."emailAddress" = v_email,
            c."riskCategory" = 'LOW', c."kycStatus" = p_kyc, c."kycDate" = v_kyc_date, c."lastRekycOn" = v_kyc_date,
            c."rekycDueOn" = TIMESTAMP '2030-12-31 00:00:00', c."branchId" = v_branch, c."status" = 'APPROVED', c."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "isIndividual", "ucic", "panType", "panCardNumber", "aadhaarNumber", "primaryMobileNumber",
            "emailAddress", "riskCategory", "kycStatus", "kycDate", "lastRekycOn", "rekycDueOn", "branchId", "status", "createdAt", "isDeleted")
            VALUES (p_id, 1, v_ucic, 'PAN', v_pan, v_aadhaar, v_mobile, v_email, 'LOW', p_kyc, v_kyc_date, v_kyc_date,
            TIMESTAMP '2030-12-31 00:00:00', v_branch, 'APPROVED', SYSTIMESTAMP, 0);

        MERGE INTO "INDIVIDUAL_CUSTOMERS" i USING (SELECT p_id AS id FROM dual) s ON (i."customerDetails_Id" = s.id)
        WHEN MATCHED THEN UPDATE SET i."salutation" = p_salutation, i."firstName" = p_first, i."middleName" = p_middle, i."lastName" = p_last,
            i."gender" = p_gender, i."dateOfBirth" = p_dob, i."nationality" = 'Indian', i."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customerDetails_Id", "salutation", "firstName", "middleName", "lastName", "gender",
            "dateOfBirth", "nationality", "isDeleted")
            VALUES (v_row_id, p_id, p_salutation, p_first, p_middle, p_last, p_gender, p_dob, 'Indian', 0);

        MERGE INTO "CUSTOMER_ADDRESS_DETAILS" d USING (SELECT v_row_id AS id FROM dual) s ON (d."id" = s.id)
        WHEN MATCHED THEN UPDATE SET d."addressLine1" = p_address, d."addressLine2" = p_area, d."cityName" = 'Pune',
            d."stateName" = 'Maharashtra', d."countryName" = 'India', d."pincodeName" = p_pincode, d."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "addressLine1", "addressLine2", "cityName", "stateName", "countryName",
            "pincodeName", "createdAt", "isDeleted")
            VALUES (v_row_id, p_id, p_address, p_area, 'Pune', 'Maharashtra', 'India', p_pincode, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT" a USING (SELECT p_id AS id FROM dual) s ON (a."id" = s.id)
        WHEN MATCHED THEN UPDATE SET a."accountNumber" = v_acno, a."accountCode" = v_accode, a."branch_Id" = v_branch,
            a."scheme_Id" = v_scheme, a."generalLedger_Id" = v_gl_id, a."currentStatus" = 0, a."dateOfOpening" = p_opened,
            a."actualBalance" = p_balance, a."shadowBalance" = p_balance, a."ucic" = v_ucic, a."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "accountNumber", "accountCode", "branch_Id", "scheme_Id", "generalLedger_Id", "currentStatus",
            "dateOfOpening", "actualBalance", "shadowBalance", "ucic", "createdAt", "isDeleted")
            VALUES (p_id, v_acno, v_accode, v_branch, v_scheme, v_gl_id, 0, p_opened, p_balance, p_balance, v_ucic, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT_CUSTOMER" ac USING (SELECT p_id AS id FROM dual) s ON (ac."id" = s.id)
        WHEN MATCHED THEN UPDATE SET ac."customer_Id" = p_id, ac."account_Id" = p_id, ac."customerAccountRelationshipType" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "account_Id", "customerAccountRelationshipType") VALUES (p_id, p_id, p_id, 0);

        IF p_id = c_id THEN
            v_bal := p_balance;
        END IF;
        DBMS_OUTPUT.PUT_LINE('Customer ' || p_id || ': ' || p_salutation || ' ' || p_first || ' ' || p_middle || ' ' || p_last ||
            ', UCIC ' || v_ucic || ', account ' || v_acno || ', opened ' || p_opened || ', GL id ' || NVL(TO_CHAR(v_gl_id), 'none (scheme has no GL)'));
    END;

    -- Writes TRANSACTIONS, and FRM_TXN_24H too when the row is from the last 24 hours (that table holds only 24 hours;
    -- same mapping as FrmTxn24hPurgeJob). A trigger row is also queued as an API call, printed at the end.
    -- type 0 Credit / 1 Debit | mode 0 Cash, 1 Cheque, 4 NEFT, 5 RTGS, 6 IMPS, 7 UPI, 8 Card
    -- channel 0 Branch, 1 ATM, 3 Clearing, 4 EChannel, 6 POS | category 0 Withdrawal, 1 Deposit, 4 Transfer
    PROCEDURE txn(p_at DATE, p_type NUMBER, p_mode NUMBER, p_channel NUMBER, p_category NUMBER, p_amount NUMBER,
                  p_narration VARCHAR2, p_trigger BOOLEAN DEFAULT FALSE) IS
    BEGIN
        v_bal := v_bal + CASE p_type WHEN 0 THEN p_amount ELSE -p_amount END;
        INSERT INTO "TRANSACTIONS" ("id", "referenceNumber", "type", "category", "amount", "runningBalance", "status",
            "currency", "transactionDateTime", "valueDateTime", "narration", "channel", "modeOfTransaction",
            "account_Id", "customer_Id", "branch_Id", "isReversed", "isDeleted")
        VALUES (v_id, 'FLT' || v_id, p_type, p_category, p_amount, v_bal, 'SUCCESS', 'INR', p_at, p_at, p_narration,
            p_channel, p_mode, c_id, c_id, v_branch, 0, 0);

        IF p_at > v_now - 1 THEN
            INSERT INTO "FRM_TXN_24H" ("Id", "account_Id", "customer_Id", "transactionDateTime", "amount", "type",
                "modeOfTransaction", "channel", "category", "flags")
            VALUES (v_id, c_id, c_id, p_at, p_amount, CASE p_type WHEN 0 THEN 'Credit' ELSE 'Debit' END,
                CASE WHEN UPPER(p_narration) LIKE '%BY CASH%' THEN 0 ELSE p_mode END, p_channel, p_category, 0);
            v_n := v_n + 1;
        END IF;

        IF p_trigger THEN
            v_json := '{"transactionId":' || v_id || ',"referenceNumber":"FLT' || v_id || '","account_Id":' || c_id ||
                ',"customer_Id":' || c_id || ',"branch_Id":' || v_branch || ',"type":' || p_type ||
                ',"modeOfTransaction":' || p_mode || ',"channel":' || p_channel || ',"category":' || p_category ||
                ',"amount":' || p_amount ||
                ',"transactionDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"valueDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"narration":"' || p_narration || '"}';
            v_payloads := v_payloads || v_json || CHR(10);
            v_calls := v_calls || 'Invoke-RestMethod -Method Post -Uri ''' || v_url ||
                ''' -Headers @{Authorization=''Bearer live-test''} -ContentType ''application/json'' -Body ''' ||
                v_json || ''' | ConvertTo-Json -Depth 6' || CHR(10);
        END IF;
        v_id := v_id + 1;
    END;
BEGIN
    -- New ids every run: the next free block of 100 in this rule's own range, so rules never collide with each other,
    -- with real transactions, or with an earlier alert of this rule.
    SELECT GREATEST(
             NVL((SELECT MAX("id") FROM "TRANSACTIONS" WHERE "id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("Id") FROM "FRM_TXN_24H" WHERE "Id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("sourceRecordId") FROM "FRM_ALERT_GENERATED_FOR_DATA" WHERE "sourceRecordId" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1))
      INTO v_id FROM dual;
    v_id := (TRUNC(v_id / 100) + 1) * 100 + 1;
    IF v_id > c_id_from + 99900 THEN
        RAISE_APPLICATION_ERROR(-20002, 'Transaction id range of this rule is used up. Nothing changed.');
    END IF;

    setup(c_id, 'Mrs', 'Sneha', 'Amit', 'Deshpande', 'FEMALE', '1990-11-23',
          'Flat 4, Gulmohar Apartments', 'Karve Nagar', '411052', p_opened => '2020-02-17');
    -- Normal hours history: 10 past days, one credit a day in the 5-minute slot 4 hours from now. The job's 10th-90th
    -- percentile then gives exactly that slot, so the current time is outside normal hours.
    v_slot := TRUNC(((v_now + 4/24) - TRUNC(v_now + 4/24)) * 288 + 0.000001);
    FOR k IN REVERSE 1 .. 10 LOOP
        v_ts := TRUNC(v_now) - k + NUMTODSINTERVAL(v_slot * 5, 'MINUTE');
        txn(v_ts, 0, 4, 4, 4, 5000, 'NEFT CR FLT');
    END LOOP;
    txn(v_now, 1, 7, 4, 4, 500, 'UPI DR FLT OUT');
    txn(v_now, 1, 7, 4, 4, 500, 'UPI DR FLT OUT');
    txn(v_now, 1, 7, 4, 4, 500, 'UPI DR FLT OUT', TRUE);

    UPDATE "ACCOUNT" SET "actualBalance" = v_bal, "shadowBalance" = v_bal WHERE "id" = c_id;

    COMMIT;

    DBMS_OUTPUT.PUT_LINE('B6.5: TRANSACTIONS written for customer/account ' || c_id || ' at ' || TO_CHAR(v_now, 'YYYY-MM-DD HH24:MI'));
    DBMS_OUTPUT.PUT_LINE('FRM_TXN_24H: ' || v_n || ' row(s) of the last 24 hours written, incl. the trigger. FrmTxn24hPurgeJob is not needed.');
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 1 - run cron job(s): FrmCustomerSummaryJob (normal hours; RESET first if it already ran today)');
    DBMS_OUTPUT.PUT_LINE('STEP 2 - check the data:');
    DBMS_OUTPUT.PUT_LINE('  SELECT "normalTxnStartTime", "normalTxnEndTime" FROM "FRM_CUSTOMER_SUMMARY" WHERE "customer_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected ' || TO_CHAR(TRUNC(v_now) + NUMTODSINTERVAL(v_slot * 5, 'MINUTE'), 'HH24:MI:SS') || ' / ' || TO_CHAR(TRUNC(v_now) + NUMTODSINTERVAL(v_slot * 5 + 4, 'MINUTE') + NUMTODSINTERVAL(59, 'SECOND'), 'HH24:MI:SS'));
    DBMS_OUTPUT.PUT_LINE('  SELECT COUNT(*) FROM "FRM_TXN_24H" WHERE "account_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected ' || v_n);
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 3 - send to the live API. Postman body with the exact id and time of this run (one line = one request):');
    DBMS_OUTPUT.PUT_LINE(v_payloads);
    DBMS_OUTPUT.PUT_LINE('or the same in PowerShell:');
    DBMS_OUTPUT.PUT_LINE(v_calls);
END;
/

/*
A2.1 New account heavy use
Rule key   : newAccountHeavyCreditsInFirstNDays and newAccountHeavyDebitsInFirstNDays (2 rules)
Parameters : LastNDays = 30
Condition  : credits >= 500000, debits >= 200000   (test values, not bank thresholds)

1. Run this block.
2. Job: Account summary job (FrmAccountSummaryJob). The rules must already be live
3. Send the body below in Postman, any time on the same day.
   POST http://localhost:5007/common/frm/live-alerts/evaluate-transaction   (header Authorization: Bearer live-test)
Expected   : alert. body 1: credits 100000 + 20000 + 400000 + 400000 = 920000; body 2: debits 30000 + 180000 + 180000 = 390000

POSTMAN BODY 1 of 2:
{
    "transactionId": 1600410001,
    "referenceNumber": "FLT1600410001",
    "account_Id": 410,
    "customer_Id": 410,
    "branch_Id": 201,
    "type": 0,
    "category": 4,
    "amount": 400000,
    "transactionDateTime": "2026-12-24T23:51:00",
    "valueDateTime": "2026-12-24T23:51:00",
    "modeOfTransaction": 4,
    "channel": 4,
    "narration": "NEFT CR FLT NAC"
}

POSTMAN BODY 2 of 2:
{
    "transactionId": 1600410002,
    "referenceNumber": "FLT1600410002",
    "account_Id": 410,
    "customer_Id": 410,
    "branch_Id": 201,
    "type": 1,
    "category": 4,
    "amount": 180000,
    "transactionDateTime": "2026-12-24T23:51:00",
    "valueDateTime": "2026-12-24T23:51:00",
    "modeOfTransaction": 5,
    "channel": 4,
    "narration": "RTGS DR FLT NAC"
}

The rows of this block are dated 23:50 of the day you run it, so the body (23:51) always matches.
On another day: change 2026-12-24 in the body to that day.
To raise another alert: run the block again and increase transactionId by 2 (an id that already raised an alert is ignored).
*/
DECLARE
    v_now    DATE          := TRUNC(SYSDATE) + 23/24 + 50/1440;   -- rows are dated 23:50 of today, so the fixed 23:51 body in the comment matches
    v_branch NUMBER        := 201;
    v_scheme NUMBER        := 2;
    v_url    VARCHAR2(200) := 'http://localhost:5007/common/frm/live-alerts/evaluate-transaction';
    c_id     CONSTANT NUMBER := 410;   -- customer id = account id of the customer that transacts
    v_first  NUMBER;
    v_id     NUMBER;
    v_bad    NUMBER;
    v_ts     DATE;
    v_slot   NUMBER;
    v_n      NUMBER := 0;   -- rows written to FRM_TXN_24H
    v_sum1   NUMBER;
    v_cnt1   NUMBER;
    v_sum2   NUMBER;
    v_cnt2   NUMBER;
    v_calls  VARCHAR2(32767);
    v_json   VARCHAR2(4000);
    v_payloads VARCHAR2(32767);
    c_id_from CONSTANT NUMBER := 1500000000 + c_id * 100000;   -- this rule's own transaction id range (100000 ids)
    v_bal    NUMBER := 0;   -- running balance of c_id

    -- Customer, name, address, account and link for id p_id. Also removes this customer's earlier test TRANSACTIONS and FRM_TXN_24H rows.
    -- UCIC = 8000000 + id. Account number = branch code + GL head (3) + account code (6), as the Data-Mapper builds it.
    -- PAN (ZZZP.), Aadhaar (starts with 1), email (example.com) and address are dummy values of valid length.
    PROCEDURE setup(p_id NUMBER, p_salutation VARCHAR2, p_first VARCHAR2, p_middle VARCHAR2, p_last VARCHAR2,
                    p_gender VARCHAR2, p_dob VARCHAR2, p_address VARCHAR2, p_area VARCHAR2, p_pincode VARCHAR2,
                    p_opened VARCHAR2 DEFAULT '2021-06-14', p_balance NUMBER DEFAULT 150000,
                    p_pan_missing BOOLEAN DEFAULT FALSE, p_kyc VARCHAR2 DEFAULT 'COMPLETED', p_mobile VARCHAR2 DEFAULT NULL) IS
        v_old_ucic VARCHAR2(20)  := 'FLTC' || TO_CHAR(p_id, 'FM0000');   -- UCIC written by the older version of these scripts
        v_ucic     VARCHAR2(20)  := TO_CHAR(8000000 + p_id);
        v_accode   VARCHAR2(20)  := TO_CHAR(900000 + p_id);
        v_mobile   VARCHAR2(10)  := NVL(p_mobile, '90000' || TO_CHAR(p_id, 'FM00000'));
        v_aadhaar  VARCHAR2(12)  := '1000' || TO_CHAR(p_id, 'FM00000000');
        v_email    VARCHAR2(100) := LOWER(p_first || '.' || p_last) || '@example.com';
        v_row_id   NUMBER        := 9800000 + p_id;                      -- id of the name and address rows
        v_pan      VARCHAR2(10);
        v_kyc_date DATE;
        v_br_code  VARCHAR2(20);
        v_gl_id    NUMBER;
        v_gl_head  VARCHAR2(20);
        v_acno     VARCHAR2(40);
    BEGIN
        IF NOT p_pan_missing THEN
            v_pan := 'ZZZP' || UPPER(SUBSTR(p_last, 1, 1)) || TO_CHAR(p_id, 'FM0000') || 'Z';
        END IF;
        IF p_kyc = 'COMPLETED' THEN
            v_kyc_date := TO_DATE(p_opened, 'YYYY-MM-DD');
        END IF;

        SELECT MAX(REGEXP_SUBSTR("code", '[0-9]+')) INTO v_br_code FROM "BRANCH" WHERE "id" = v_branch;
        SELECT MAX(g."id"), MAX(TO_CHAR(g."accountHead")) INTO v_gl_id, v_gl_head
          FROM "SCHEME" s JOIN "GENERAL_LEDGER" g ON g."id" = s."generalLedger_Id" WHERE s."id" = v_scheme;
        v_br_code := NVL(v_br_code, TO_CHAR(v_branch));
        v_gl_head := NVL(v_gl_head, TO_CHAR(v_scheme));
        v_acno := LPAD(v_br_code, GREATEST(LENGTH(v_br_code), 2), '0') || LPAD(v_gl_head, GREATEST(LENGTH(v_gl_head), 3), '0') || v_accode;

        SELECT COUNT(*) INTO v_bad FROM dual WHERE
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT_CUSTOMER" WHERE "id" = p_id AND (NVL("account_Id", -1) <> p_id OR NVL("customer_Id", -1) <> p_id)) OR
            EXISTS (SELECT 1 FROM "INDIVIDUAL_CUSTOMERS" WHERE "id" = v_row_id AND "customerDetails_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_ADDRESS_DETAILS" WHERE "id" = v_row_id AND "customer_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "ucic" = v_ucic AND "id" <> p_id) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "accountNumber" = v_acno AND "id" <> p_id);
        IF v_bad > 0 THEN
            RAISE_APPLICATION_ERROR(-20001, 'Id ' || p_id || ', UCIC ' || v_ucic || ' or account number ' || v_acno || ' belongs to another customer/account. Change the id. Nothing changed.');
        END IF;

        DELETE FROM "TRANSACTIONS" WHERE "customer_Id" = p_id AND "referenceNumber" LIKE 'FLT%';
        DELETE FROM "FRM_TXN_24H" WHERE "customer_Id" = p_id OR "account_Id" = p_id;

        MERGE INTO "CUSTOMER_DETAILS" c USING (SELECT p_id AS id FROM dual) s ON (c."id" = s.id)
        WHEN MATCHED THEN UPDATE SET c."isIndividual" = 1, c."ucic" = v_ucic, c."panType" = 'PAN', c."panCardNumber" = v_pan,
            c."aadhaarNumber" = v_aadhaar, c."primaryMobileNumber" = v_mobile, c."altMobileNumber" = NULL, c."emailAddress" = v_email,
            c."riskCategory" = 'LOW', c."kycStatus" = p_kyc, c."kycDate" = v_kyc_date, c."lastRekycOn" = v_kyc_date,
            c."rekycDueOn" = TIMESTAMP '2030-12-31 00:00:00', c."branchId" = v_branch, c."status" = 'APPROVED', c."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "isIndividual", "ucic", "panType", "panCardNumber", "aadhaarNumber", "primaryMobileNumber",
            "emailAddress", "riskCategory", "kycStatus", "kycDate", "lastRekycOn", "rekycDueOn", "branchId", "status", "createdAt", "isDeleted")
            VALUES (p_id, 1, v_ucic, 'PAN', v_pan, v_aadhaar, v_mobile, v_email, 'LOW', p_kyc, v_kyc_date, v_kyc_date,
            TIMESTAMP '2030-12-31 00:00:00', v_branch, 'APPROVED', SYSTIMESTAMP, 0);

        MERGE INTO "INDIVIDUAL_CUSTOMERS" i USING (SELECT p_id AS id FROM dual) s ON (i."customerDetails_Id" = s.id)
        WHEN MATCHED THEN UPDATE SET i."salutation" = p_salutation, i."firstName" = p_first, i."middleName" = p_middle, i."lastName" = p_last,
            i."gender" = p_gender, i."dateOfBirth" = p_dob, i."nationality" = 'Indian', i."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customerDetails_Id", "salutation", "firstName", "middleName", "lastName", "gender",
            "dateOfBirth", "nationality", "isDeleted")
            VALUES (v_row_id, p_id, p_salutation, p_first, p_middle, p_last, p_gender, p_dob, 'Indian', 0);

        MERGE INTO "CUSTOMER_ADDRESS_DETAILS" d USING (SELECT v_row_id AS id FROM dual) s ON (d."id" = s.id)
        WHEN MATCHED THEN UPDATE SET d."addressLine1" = p_address, d."addressLine2" = p_area, d."cityName" = 'Pune',
            d."stateName" = 'Maharashtra', d."countryName" = 'India', d."pincodeName" = p_pincode, d."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "addressLine1", "addressLine2", "cityName", "stateName", "countryName",
            "pincodeName", "createdAt", "isDeleted")
            VALUES (v_row_id, p_id, p_address, p_area, 'Pune', 'Maharashtra', 'India', p_pincode, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT" a USING (SELECT p_id AS id FROM dual) s ON (a."id" = s.id)
        WHEN MATCHED THEN UPDATE SET a."accountNumber" = v_acno, a."accountCode" = v_accode, a."branch_Id" = v_branch,
            a."scheme_Id" = v_scheme, a."generalLedger_Id" = v_gl_id, a."currentStatus" = 0, a."dateOfOpening" = p_opened,
            a."actualBalance" = p_balance, a."shadowBalance" = p_balance, a."ucic" = v_ucic, a."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "accountNumber", "accountCode", "branch_Id", "scheme_Id", "generalLedger_Id", "currentStatus",
            "dateOfOpening", "actualBalance", "shadowBalance", "ucic", "createdAt", "isDeleted")
            VALUES (p_id, v_acno, v_accode, v_branch, v_scheme, v_gl_id, 0, p_opened, p_balance, p_balance, v_ucic, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT_CUSTOMER" ac USING (SELECT p_id AS id FROM dual) s ON (ac."id" = s.id)
        WHEN MATCHED THEN UPDATE SET ac."customer_Id" = p_id, ac."account_Id" = p_id, ac."customerAccountRelationshipType" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "account_Id", "customerAccountRelationshipType") VALUES (p_id, p_id, p_id, 0);

        IF p_id = c_id THEN
            v_bal := p_balance;
        END IF;
        DBMS_OUTPUT.PUT_LINE('Customer ' || p_id || ': ' || p_salutation || ' ' || p_first || ' ' || p_middle || ' ' || p_last ||
            ', UCIC ' || v_ucic || ', account ' || v_acno || ', opened ' || p_opened || ', GL id ' || NVL(TO_CHAR(v_gl_id), 'none (scheme has no GL)'));
    END;

    -- Writes TRANSACTIONS, and FRM_TXN_24H too when the row is from the last 24 hours (that table holds only 24 hours;
    -- same mapping as FrmTxn24hPurgeJob). A trigger row is also queued as an API call, printed at the end.
    -- type 0 Credit / 1 Debit | mode 0 Cash, 1 Cheque, 4 NEFT, 5 RTGS, 6 IMPS, 7 UPI, 8 Card
    -- channel 0 Branch, 1 ATM, 3 Clearing, 4 EChannel, 6 POS | category 0 Withdrawal, 1 Deposit, 4 Transfer
    PROCEDURE txn(p_at DATE, p_type NUMBER, p_mode NUMBER, p_channel NUMBER, p_category NUMBER, p_amount NUMBER,
                  p_narration VARCHAR2, p_trigger BOOLEAN DEFAULT FALSE) IS
    BEGIN
        v_bal := v_bal + CASE p_type WHEN 0 THEN p_amount ELSE -p_amount END;
        INSERT INTO "TRANSACTIONS" ("id", "referenceNumber", "type", "category", "amount", "runningBalance", "status",
            "currency", "transactionDateTime", "valueDateTime", "narration", "channel", "modeOfTransaction",
            "account_Id", "customer_Id", "branch_Id", "isReversed", "isDeleted")
        VALUES (v_id, 'FLT' || v_id, p_type, p_category, p_amount, v_bal, 'SUCCESS', 'INR', p_at, p_at, p_narration,
            p_channel, p_mode, c_id, c_id, v_branch, 0, 0);

        IF p_at > v_now - 1 THEN
            INSERT INTO "FRM_TXN_24H" ("Id", "account_Id", "customer_Id", "transactionDateTime", "amount", "type",
                "modeOfTransaction", "channel", "category", "flags")
            VALUES (v_id, c_id, c_id, p_at, p_amount, CASE p_type WHEN 0 THEN 'Credit' ELSE 'Debit' END,
                CASE WHEN UPPER(p_narration) LIKE '%BY CASH%' THEN 0 ELSE p_mode END, p_channel, p_category, 0);
            v_n := v_n + 1;
        END IF;

        IF p_trigger THEN
            v_json := '{"transactionId":' || v_id || ',"referenceNumber":"FLT' || v_id || '","account_Id":' || c_id ||
                ',"customer_Id":' || c_id || ',"branch_Id":' || v_branch || ',"type":' || p_type ||
                ',"modeOfTransaction":' || p_mode || ',"channel":' || p_channel || ',"category":' || p_category ||
                ',"amount":' || p_amount ||
                ',"transactionDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"valueDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"narration":"' || p_narration || '"}';
            v_payloads := v_payloads || v_json || CHR(10);
            v_calls := v_calls || 'Invoke-RestMethod -Method Post -Uri ''' || v_url ||
                ''' -Headers @{Authorization=''Bearer live-test''} -ContentType ''application/json'' -Body ''' ||
                v_json || ''' | ConvertTo-Json -Depth 6' || CHR(10);
        END IF;
        v_id := v_id + 1;
    END;
BEGIN
    -- New ids every run: the next free block of 100 in this rule's own range, so rules never collide with each other,
    -- with real transactions, or with an earlier alert of this rule.
    SELECT GREATEST(
             NVL((SELECT MAX("id") FROM "TRANSACTIONS" WHERE "id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("Id") FROM "FRM_TXN_24H" WHERE "Id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("sourceRecordId") FROM "FRM_ALERT_GENERATED_FOR_DATA" WHERE "sourceRecordId" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1))
      INTO v_id FROM dual;
    v_id := (TRUNC(v_id / 100) + 1) * 100 + 1;
    IF v_id > c_id_from + 99900 THEN
        RAISE_APPLICATION_ERROR(-20002, 'Transaction id range of this rule is used up. Nothing changed.');
    END IF;

    setup(c_id, 'Mr', 'Aditya', 'Prakash', 'Shinde', 'MALE', '1998-01-19',
          'Flat 301, Green Heights', 'Wakad', '411057', p_opened => TO_CHAR(TRUNC(v_now) - 5, 'YYYY-MM-DD'), p_balance => 0);
    v_first := v_id;
    txn(v_now - 4, 0, 4, 4, 4, 100000, 'NEFT CR FLT NAC');
    txn(v_now - 3, 1, 6, 4, 4, 30000, 'IMPS DR FLT NAC');
    txn(v_now, 0, 7, 4, 4, 20000, 'UPI CR FLT NAC');
    txn(v_now, 0, 4, 4, 4, 400000, 'NEFT CR FLT NAC', TRUE);
    txn(v_now, 1, 5, 4, 4, 180000, 'RTGS DR FLT NAC', TRUE);

    UPDATE "ACCOUNT" SET "actualBalance" = v_bal, "shadowBalance" = v_bal WHERE "id" = c_id;

    COMMIT;

    DBMS_OUTPUT.PUT_LINE('A2.1: TRANSACTIONS written for customer/account ' || c_id || ' at ' || TO_CHAR(v_now, 'YYYY-MM-DD HH24:MI'));
    DBMS_OUTPUT.PUT_LINE('FRM_TXN_24H: ' || v_n || ' row(s) of the last 24 hours written, incl. the trigger. FrmTxn24hPurgeJob is not needed.');
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 1 - run cron job(s): FrmAccountSummaryJob (a new-account rule must be active today; it recounts on every run, no RESET needed)');
    DBMS_OUTPUT.PUT_LINE('STEP 2 - check the data:');
    DBMS_OUTPUT.PUT_LINE('  SELECT "newAcctCreditSum", "newAcctCreditCount", "newAcctDebitSum", "newAcctDebitCount", "newAcctFirstTxnId" FROM "FRM_ACCOUNT_SUMMARY" WHERE "account_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected 100000, 1, 30000, 1, ' || v_first);
    DBMS_OUTPUT.PUT_LINE('  SELECT COUNT(*) FROM "FRM_TXN_24H" WHERE "account_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected ' || v_n);
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 3 - send to the live API. Postman body with the exact id and time of this run (one line = one request):');
    DBMS_OUTPUT.PUT_LINE(v_payloads);
    DBMS_OUTPUT.PUT_LINE('or the same in PowerShell:');
    DBMS_OUTPUT.PUT_LINE(v_calls);
END;
/

/*
A3.2 No PAN, High Credits
Rule key   : panMissingCreditsSumThisMonth (or panMissingCreditsSumThisFinancialYear)
Parameters : none
Condition  : >= 300000   (test values, not bank thresholds)

1. Run this block.
2. Job: Customer summary job (FrmCustomerSummaryJob)
3. Send the body below in Postman, any time on the same day.
   POST http://localhost:5007/common/frm/live-alerts/evaluate-transaction   (header Authorization: Bearer live-test)
Expected   : alert. 200000 + 150000 + 150000 = 500000 today, plus earlier credits of the period

POSTMAN BODY:
{
    "transactionId": 1600312001,
    "referenceNumber": "FLT1600312001",
    "account_Id": 312,
    "customer_Id": 312,
    "branch_Id": 201,
    "type": 0,
    "category": 4,
    "amount": 150000,
    "transactionDateTime": "2026-12-24T23:51:00",
    "valueDateTime": "2026-12-24T23:51:00",
    "modeOfTransaction": 4,
    "channel": 4,
    "narration": "NEFT CR FLT PAN"
}

The rows of this block are dated 23:50 of the day you run it, so the body (23:51) always matches.
On another day: change 2026-12-24 in the body to that day.
To raise another alert: run the block again and increase transactionId by 1 (an id that already raised an alert is ignored).
*/
DECLARE
    v_now    DATE          := TRUNC(SYSDATE) + 23/24 + 50/1440;   -- rows are dated 23:50 of today, so the fixed 23:51 body in the comment matches
    v_branch NUMBER        := 201;
    v_scheme NUMBER        := 2;
    v_url    VARCHAR2(200) := 'http://localhost:5007/common/frm/live-alerts/evaluate-transaction';
    c_id     CONSTANT NUMBER := 312;   -- customer id = account id of the customer that transacts
    v_id     NUMBER;
    v_bad    NUMBER;
    v_ts     DATE;
    v_slot   NUMBER;
    v_n      NUMBER := 0;   -- rows written to FRM_TXN_24H
    v_sum1   NUMBER;
    v_cnt1   NUMBER;
    v_sum2   NUMBER;
    v_cnt2   NUMBER;
    v_calls  VARCHAR2(32767);
    v_json   VARCHAR2(4000);
    v_payloads VARCHAR2(32767);
    c_id_from CONSTANT NUMBER := 1500000000 + c_id * 100000;   -- this rule's own transaction id range (100000 ids)
    v_bal    NUMBER := 0;   -- running balance of c_id

    FUNCTION ago(p_minutes NUMBER) RETURN DATE IS BEGIN RETURN v_now - NUMTODSINTERVAL(p_minutes, 'MINUTE'); END;

    -- Customer, name, address, account and link for id p_id. Also removes this customer's earlier test TRANSACTIONS and FRM_TXN_24H rows.
    -- UCIC = 8000000 + id. Account number = branch code + GL head (3) + account code (6), as the Data-Mapper builds it.
    -- PAN (ZZZP.), Aadhaar (starts with 1), email (example.com) and address are dummy values of valid length.
    PROCEDURE setup(p_id NUMBER, p_salutation VARCHAR2, p_first VARCHAR2, p_middle VARCHAR2, p_last VARCHAR2,
                    p_gender VARCHAR2, p_dob VARCHAR2, p_address VARCHAR2, p_area VARCHAR2, p_pincode VARCHAR2,
                    p_opened VARCHAR2 DEFAULT '2021-06-14', p_balance NUMBER DEFAULT 150000,
                    p_pan_missing BOOLEAN DEFAULT FALSE, p_kyc VARCHAR2 DEFAULT 'COMPLETED', p_mobile VARCHAR2 DEFAULT NULL) IS
        v_old_ucic VARCHAR2(20)  := 'FLTC' || TO_CHAR(p_id, 'FM0000');   -- UCIC written by the older version of these scripts
        v_ucic     VARCHAR2(20)  := TO_CHAR(8000000 + p_id);
        v_accode   VARCHAR2(20)  := TO_CHAR(900000 + p_id);
        v_mobile   VARCHAR2(10)  := NVL(p_mobile, '90000' || TO_CHAR(p_id, 'FM00000'));
        v_aadhaar  VARCHAR2(12)  := '1000' || TO_CHAR(p_id, 'FM00000000');
        v_email    VARCHAR2(100) := LOWER(p_first || '.' || p_last) || '@example.com';
        v_row_id   NUMBER        := 9800000 + p_id;                      -- id of the name and address rows
        v_pan      VARCHAR2(10);
        v_kyc_date DATE;
        v_br_code  VARCHAR2(20);
        v_gl_id    NUMBER;
        v_gl_head  VARCHAR2(20);
        v_acno     VARCHAR2(40);
    BEGIN
        IF NOT p_pan_missing THEN
            v_pan := 'ZZZP' || UPPER(SUBSTR(p_last, 1, 1)) || TO_CHAR(p_id, 'FM0000') || 'Z';
        END IF;
        IF p_kyc = 'COMPLETED' THEN
            v_kyc_date := TO_DATE(p_opened, 'YYYY-MM-DD');
        END IF;

        SELECT MAX(REGEXP_SUBSTR("code", '[0-9]+')) INTO v_br_code FROM "BRANCH" WHERE "id" = v_branch;
        SELECT MAX(g."id"), MAX(TO_CHAR(g."accountHead")) INTO v_gl_id, v_gl_head
          FROM "SCHEME" s JOIN "GENERAL_LEDGER" g ON g."id" = s."generalLedger_Id" WHERE s."id" = v_scheme;
        v_br_code := NVL(v_br_code, TO_CHAR(v_branch));
        v_gl_head := NVL(v_gl_head, TO_CHAR(v_scheme));
        v_acno := LPAD(v_br_code, GREATEST(LENGTH(v_br_code), 2), '0') || LPAD(v_gl_head, GREATEST(LENGTH(v_gl_head), 3), '0') || v_accode;

        SELECT COUNT(*) INTO v_bad FROM dual WHERE
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT_CUSTOMER" WHERE "id" = p_id AND (NVL("account_Id", -1) <> p_id OR NVL("customer_Id", -1) <> p_id)) OR
            EXISTS (SELECT 1 FROM "INDIVIDUAL_CUSTOMERS" WHERE "id" = v_row_id AND "customerDetails_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_ADDRESS_DETAILS" WHERE "id" = v_row_id AND "customer_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "ucic" = v_ucic AND "id" <> p_id) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "accountNumber" = v_acno AND "id" <> p_id);
        IF v_bad > 0 THEN
            RAISE_APPLICATION_ERROR(-20001, 'Id ' || p_id || ', UCIC ' || v_ucic || ' or account number ' || v_acno || ' belongs to another customer/account. Change the id. Nothing changed.');
        END IF;

        DELETE FROM "TRANSACTIONS" WHERE "customer_Id" = p_id AND "referenceNumber" LIKE 'FLT%';
        DELETE FROM "FRM_TXN_24H" WHERE "customer_Id" = p_id OR "account_Id" = p_id;

        MERGE INTO "CUSTOMER_DETAILS" c USING (SELECT p_id AS id FROM dual) s ON (c."id" = s.id)
        WHEN MATCHED THEN UPDATE SET c."isIndividual" = 1, c."ucic" = v_ucic, c."panType" = 'PAN', c."panCardNumber" = v_pan,
            c."aadhaarNumber" = v_aadhaar, c."primaryMobileNumber" = v_mobile, c."altMobileNumber" = NULL, c."emailAddress" = v_email,
            c."riskCategory" = 'LOW', c."kycStatus" = p_kyc, c."kycDate" = v_kyc_date, c."lastRekycOn" = v_kyc_date,
            c."rekycDueOn" = TIMESTAMP '2030-12-31 00:00:00', c."branchId" = v_branch, c."status" = 'APPROVED', c."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "isIndividual", "ucic", "panType", "panCardNumber", "aadhaarNumber", "primaryMobileNumber",
            "emailAddress", "riskCategory", "kycStatus", "kycDate", "lastRekycOn", "rekycDueOn", "branchId", "status", "createdAt", "isDeleted")
            VALUES (p_id, 1, v_ucic, 'PAN', v_pan, v_aadhaar, v_mobile, v_email, 'LOW', p_kyc, v_kyc_date, v_kyc_date,
            TIMESTAMP '2030-12-31 00:00:00', v_branch, 'APPROVED', SYSTIMESTAMP, 0);

        MERGE INTO "INDIVIDUAL_CUSTOMERS" i USING (SELECT p_id AS id FROM dual) s ON (i."customerDetails_Id" = s.id)
        WHEN MATCHED THEN UPDATE SET i."salutation" = p_salutation, i."firstName" = p_first, i."middleName" = p_middle, i."lastName" = p_last,
            i."gender" = p_gender, i."dateOfBirth" = p_dob, i."nationality" = 'Indian', i."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customerDetails_Id", "salutation", "firstName", "middleName", "lastName", "gender",
            "dateOfBirth", "nationality", "isDeleted")
            VALUES (v_row_id, p_id, p_salutation, p_first, p_middle, p_last, p_gender, p_dob, 'Indian', 0);

        MERGE INTO "CUSTOMER_ADDRESS_DETAILS" d USING (SELECT v_row_id AS id FROM dual) s ON (d."id" = s.id)
        WHEN MATCHED THEN UPDATE SET d."addressLine1" = p_address, d."addressLine2" = p_area, d."cityName" = 'Pune',
            d."stateName" = 'Maharashtra', d."countryName" = 'India', d."pincodeName" = p_pincode, d."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "addressLine1", "addressLine2", "cityName", "stateName", "countryName",
            "pincodeName", "createdAt", "isDeleted")
            VALUES (v_row_id, p_id, p_address, p_area, 'Pune', 'Maharashtra', 'India', p_pincode, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT" a USING (SELECT p_id AS id FROM dual) s ON (a."id" = s.id)
        WHEN MATCHED THEN UPDATE SET a."accountNumber" = v_acno, a."accountCode" = v_accode, a."branch_Id" = v_branch,
            a."scheme_Id" = v_scheme, a."generalLedger_Id" = v_gl_id, a."currentStatus" = 0, a."dateOfOpening" = p_opened,
            a."actualBalance" = p_balance, a."shadowBalance" = p_balance, a."ucic" = v_ucic, a."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "accountNumber", "accountCode", "branch_Id", "scheme_Id", "generalLedger_Id", "currentStatus",
            "dateOfOpening", "actualBalance", "shadowBalance", "ucic", "createdAt", "isDeleted")
            VALUES (p_id, v_acno, v_accode, v_branch, v_scheme, v_gl_id, 0, p_opened, p_balance, p_balance, v_ucic, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT_CUSTOMER" ac USING (SELECT p_id AS id FROM dual) s ON (ac."id" = s.id)
        WHEN MATCHED THEN UPDATE SET ac."customer_Id" = p_id, ac."account_Id" = p_id, ac."customerAccountRelationshipType" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "account_Id", "customerAccountRelationshipType") VALUES (p_id, p_id, p_id, 0);

        IF p_id = c_id THEN
            v_bal := p_balance;
        END IF;
        DBMS_OUTPUT.PUT_LINE('Customer ' || p_id || ': ' || p_salutation || ' ' || p_first || ' ' || p_middle || ' ' || p_last ||
            ', UCIC ' || v_ucic || ', account ' || v_acno || ', opened ' || p_opened || ', GL id ' || NVL(TO_CHAR(v_gl_id), 'none (scheme has no GL)'));
    END;

    -- Writes TRANSACTIONS, and FRM_TXN_24H too when the row is from the last 24 hours (that table holds only 24 hours;
    -- same mapping as FrmTxn24hPurgeJob). A trigger row is also queued as an API call, printed at the end.
    -- type 0 Credit / 1 Debit | mode 0 Cash, 1 Cheque, 4 NEFT, 5 RTGS, 6 IMPS, 7 UPI, 8 Card
    -- channel 0 Branch, 1 ATM, 3 Clearing, 4 EChannel, 6 POS | category 0 Withdrawal, 1 Deposit, 4 Transfer
    PROCEDURE txn(p_at DATE, p_type NUMBER, p_mode NUMBER, p_channel NUMBER, p_category NUMBER, p_amount NUMBER,
                  p_narration VARCHAR2, p_trigger BOOLEAN DEFAULT FALSE) IS
    BEGIN
        v_bal := v_bal + CASE p_type WHEN 0 THEN p_amount ELSE -p_amount END;
        INSERT INTO "TRANSACTIONS" ("id", "referenceNumber", "type", "category", "amount", "runningBalance", "status",
            "currency", "transactionDateTime", "valueDateTime", "narration", "channel", "modeOfTransaction",
            "account_Id", "customer_Id", "branch_Id", "isReversed", "isDeleted")
        VALUES (v_id, 'FLT' || v_id, p_type, p_category, p_amount, v_bal, 'SUCCESS', 'INR', p_at, p_at, p_narration,
            p_channel, p_mode, c_id, c_id, v_branch, 0, 0);

        IF p_at > v_now - 1 THEN
            INSERT INTO "FRM_TXN_24H" ("Id", "account_Id", "customer_Id", "transactionDateTime", "amount", "type",
                "modeOfTransaction", "channel", "category", "flags")
            VALUES (v_id, c_id, c_id, p_at, p_amount, CASE p_type WHEN 0 THEN 'Credit' ELSE 'Debit' END,
                CASE WHEN UPPER(p_narration) LIKE '%BY CASH%' THEN 0 ELSE p_mode END, p_channel, p_category, 0);
            v_n := v_n + 1;
        END IF;

        IF p_trigger THEN
            v_json := '{"transactionId":' || v_id || ',"referenceNumber":"FLT' || v_id || '","account_Id":' || c_id ||
                ',"customer_Id":' || c_id || ',"branch_Id":' || v_branch || ',"type":' || p_type ||
                ',"modeOfTransaction":' || p_mode || ',"channel":' || p_channel || ',"category":' || p_category ||
                ',"amount":' || p_amount ||
                ',"transactionDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"valueDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"narration":"' || p_narration || '"}';
            v_payloads := v_payloads || v_json || CHR(10);
            v_calls := v_calls || 'Invoke-RestMethod -Method Post -Uri ''' || v_url ||
                ''' -Headers @{Authorization=''Bearer live-test''} -ContentType ''application/json'' -Body ''' ||
                v_json || ''' | ConvertTo-Json -Depth 6' || CHR(10);
        END IF;
        v_id := v_id + 1;
    END;
BEGIN
    -- New ids every run: the next free block of 100 in this rule's own range, so rules never collide with each other,
    -- with real transactions, or with an earlier alert of this rule.
    SELECT GREATEST(
             NVL((SELECT MAX("id") FROM "TRANSACTIONS" WHERE "id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("Id") FROM "FRM_TXN_24H" WHERE "Id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("sourceRecordId") FROM "FRM_ALERT_GENERATED_FOR_DATA" WHERE "sourceRecordId" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1))
      INTO v_id FROM dual;
    v_id := (TRUNC(v_id / 100) + 1) * 100 + 1;
    IF v_id > c_id_from + 99900 THEN
        RAISE_APPLICATION_ERROR(-20002, 'Transaction id range of this rule is used up. Nothing changed.');
    END IF;

    setup(c_id, 'Mr', 'Sanjay', 'Vitthal', 'Pawar', 'MALE', '1975-03-02',
          'House 21, Ganesh Nagar', 'Bibwewadi', '411037', p_opened => '2017-11-20', p_pan_missing => TRUE);
    txn(ago(57600), 0, 4, 4, 4, 50000, 'NEFT CR FLT PAN');
    txn(ago(7200), 0, 4, 4, 4, 50000, 'NEFT CR FLT PAN');
    txn(ago(10), 0, 4, 4, 4, 200000, 'NEFT CR FLT PAN');
    -- Expected totals before today (month = 1st of this month, FY = 1 April), read back from TRANSACTIONS.
    SELECT NVL(SUM(CASE WHEN "transactionDateTime" >= TRUNC(v_now, 'MM') THEN "amount" END), 0),
           COUNT(CASE WHEN "transactionDateTime" >= TRUNC(v_now, 'MM') THEN 1 END), NVL(SUM("amount"), 0), COUNT(*)
      INTO v_sum1, v_cnt1, v_sum2, v_cnt2
      FROM "TRANSACTIONS"
     WHERE "customer_Id" = c_id AND "type" = 0 AND "referenceNumber" LIKE 'FLT%'
       AND "transactionDateTime" >= ADD_MONTHS(TRUNC(ADD_MONTHS(v_now, -3), 'YYYY'), 3) AND "transactionDateTime" < TRUNC(v_now);
    txn(v_now, 0, 4, 4, 4, 150000, 'NEFT CR FLT PAN', TRUE);

    UPDATE "ACCOUNT" SET "actualBalance" = v_bal, "shadowBalance" = v_bal WHERE "id" = c_id;

    COMMIT;

    DBMS_OUTPUT.PUT_LINE('A3.2: TRANSACTIONS written for customer/account ' || c_id || ' at ' || TO_CHAR(v_now, 'YYYY-MM-DD HH24:MI'));
    DBMS_OUTPUT.PUT_LINE('FRM_TXN_24H: ' || v_n || ' row(s) of the last 24 hours written, incl. the trigger. FrmTxn24hPurgeJob is not needed.');
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 1 - run cron job(s): FrmCustomerSummaryJob (PAN step, full rebuild every run)');
    DBMS_OUTPUT.PUT_LINE('STEP 2 - check the data:');
    DBMS_OUTPUT.PUT_LINE('  SELECT "panMissing", "creditSumThisMonth", "creditCountThisMonth", "creditSumThisFy", "creditCountThisFy" FROM "FRM_CUSTOMER_SUMMARY" WHERE "customer_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected 1, ' || v_sum1 || ', ' || v_cnt1 || ', ' || v_sum2 || ', ' || v_cnt2 || '  -> live month total ' || (v_sum1 + 350000) || ', FY total ' || (v_sum2 + 350000));
    DBMS_OUTPUT.PUT_LINE('  SELECT COUNT(*) FROM "FRM_TXN_24H" WHERE "customer_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected ' || v_n);
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 3 - send to the live API. Postman body with the exact id and time of this run (one line = one request):');
    DBMS_OUTPUT.PUT_LINE(v_payloads);
    DBMS_OUTPUT.PUT_LINE('or the same in PowerShell:');
    DBMS_OUTPUT.PUT_LINE(v_calls);
END;
/

/*
A3.1 Activity on incomplete KYC
Rule key   : kycBadTransactionsCountToday
Parameters : none
Condition  : >= 3   (test values, not bank thresholds)

1. Run this block.
2. Job: Customer summary job (FrmCustomerSummaryJob)
3. Send the body below in Postman, any time on the same day.
   POST http://localhost:5007/common/frm/live-alerts/evaluate-transaction   (header Authorization: Bearer live-test)
Expected   : alert. 3 + 1 transactions today with KYC pending = 4

POSTMAN BODY:
{
    "transactionId": 1600325001,
    "referenceNumber": "FLT1600325001",
    "account_Id": 325,
    "customer_Id": 325,
    "branch_Id": 201,
    "type": 1,
    "category": 4,
    "amount": 2000,
    "transactionDateTime": "2026-12-24T23:51:00",
    "valueDateTime": "2026-12-24T23:51:00",
    "modeOfTransaction": 7,
    "channel": 4,
    "narration": "UPI DR FLT KYC"
}

The rows of this block are dated 23:50 of the day you run it, so the body (23:51) always matches.
On another day: change 2026-12-24 in the body to that day.
To raise another alert: run the block again and increase transactionId by 1 (an id that already raised an alert is ignored).
*/
DECLARE
    v_now    DATE          := TRUNC(SYSDATE) + 23/24 + 50/1440;   -- rows are dated 23:50 of today, so the fixed 23:51 body in the comment matches
    v_branch NUMBER        := 201;
    v_scheme NUMBER        := 2;
    v_url    VARCHAR2(200) := 'http://localhost:5007/common/frm/live-alerts/evaluate-transaction';
    c_id     CONSTANT NUMBER := 325;   -- customer id = account id of the customer that transacts
    v_id     NUMBER;
    v_bad    NUMBER;
    v_ts     DATE;
    v_slot   NUMBER;
    v_n      NUMBER := 0;   -- rows written to FRM_TXN_24H
    v_sum1   NUMBER;
    v_cnt1   NUMBER;
    v_sum2   NUMBER;
    v_cnt2   NUMBER;
    v_calls  VARCHAR2(32767);
    v_json   VARCHAR2(4000);
    v_payloads VARCHAR2(32767);
    c_id_from CONSTANT NUMBER := 1500000000 + c_id * 100000;   -- this rule's own transaction id range (100000 ids)
    v_bal    NUMBER := 0;   -- running balance of c_id

    -- Customer, name, address, account and link for id p_id. Also removes this customer's earlier test TRANSACTIONS and FRM_TXN_24H rows.
    -- UCIC = 8000000 + id. Account number = branch code + GL head (3) + account code (6), as the Data-Mapper builds it.
    -- PAN (ZZZP.), Aadhaar (starts with 1), email (example.com) and address are dummy values of valid length.
    PROCEDURE setup(p_id NUMBER, p_salutation VARCHAR2, p_first VARCHAR2, p_middle VARCHAR2, p_last VARCHAR2,
                    p_gender VARCHAR2, p_dob VARCHAR2, p_address VARCHAR2, p_area VARCHAR2, p_pincode VARCHAR2,
                    p_opened VARCHAR2 DEFAULT '2021-06-14', p_balance NUMBER DEFAULT 150000,
                    p_pan_missing BOOLEAN DEFAULT FALSE, p_kyc VARCHAR2 DEFAULT 'COMPLETED', p_mobile VARCHAR2 DEFAULT NULL) IS
        v_old_ucic VARCHAR2(20)  := 'FLTC' || TO_CHAR(p_id, 'FM0000');   -- UCIC written by the older version of these scripts
        v_ucic     VARCHAR2(20)  := TO_CHAR(8000000 + p_id);
        v_accode   VARCHAR2(20)  := TO_CHAR(900000 + p_id);
        v_mobile   VARCHAR2(10)  := NVL(p_mobile, '90000' || TO_CHAR(p_id, 'FM00000'));
        v_aadhaar  VARCHAR2(12)  := '1000' || TO_CHAR(p_id, 'FM00000000');
        v_email    VARCHAR2(100) := LOWER(p_first || '.' || p_last) || '@example.com';
        v_row_id   NUMBER        := 9800000 + p_id;                      -- id of the name and address rows
        v_pan      VARCHAR2(10);
        v_kyc_date DATE;
        v_br_code  VARCHAR2(20);
        v_gl_id    NUMBER;
        v_gl_head  VARCHAR2(20);
        v_acno     VARCHAR2(40);
    BEGIN
        IF NOT p_pan_missing THEN
            v_pan := 'ZZZP' || UPPER(SUBSTR(p_last, 1, 1)) || TO_CHAR(p_id, 'FM0000') || 'Z';
        END IF;
        IF p_kyc = 'COMPLETED' THEN
            v_kyc_date := TO_DATE(p_opened, 'YYYY-MM-DD');
        END IF;

        SELECT MAX(REGEXP_SUBSTR("code", '[0-9]+')) INTO v_br_code FROM "BRANCH" WHERE "id" = v_branch;
        SELECT MAX(g."id"), MAX(TO_CHAR(g."accountHead")) INTO v_gl_id, v_gl_head
          FROM "SCHEME" s JOIN "GENERAL_LEDGER" g ON g."id" = s."generalLedger_Id" WHERE s."id" = v_scheme;
        v_br_code := NVL(v_br_code, TO_CHAR(v_branch));
        v_gl_head := NVL(v_gl_head, TO_CHAR(v_scheme));
        v_acno := LPAD(v_br_code, GREATEST(LENGTH(v_br_code), 2), '0') || LPAD(v_gl_head, GREATEST(LENGTH(v_gl_head), 3), '0') || v_accode;

        SELECT COUNT(*) INTO v_bad FROM dual WHERE
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT_CUSTOMER" WHERE "id" = p_id AND (NVL("account_Id", -1) <> p_id OR NVL("customer_Id", -1) <> p_id)) OR
            EXISTS (SELECT 1 FROM "INDIVIDUAL_CUSTOMERS" WHERE "id" = v_row_id AND "customerDetails_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_ADDRESS_DETAILS" WHERE "id" = v_row_id AND "customer_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "ucic" = v_ucic AND "id" <> p_id) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "accountNumber" = v_acno AND "id" <> p_id);
        IF v_bad > 0 THEN
            RAISE_APPLICATION_ERROR(-20001, 'Id ' || p_id || ', UCIC ' || v_ucic || ' or account number ' || v_acno || ' belongs to another customer/account. Change the id. Nothing changed.');
        END IF;

        DELETE FROM "TRANSACTIONS" WHERE "customer_Id" = p_id AND "referenceNumber" LIKE 'FLT%';
        DELETE FROM "FRM_TXN_24H" WHERE "customer_Id" = p_id OR "account_Id" = p_id;

        MERGE INTO "CUSTOMER_DETAILS" c USING (SELECT p_id AS id FROM dual) s ON (c."id" = s.id)
        WHEN MATCHED THEN UPDATE SET c."isIndividual" = 1, c."ucic" = v_ucic, c."panType" = 'PAN', c."panCardNumber" = v_pan,
            c."aadhaarNumber" = v_aadhaar, c."primaryMobileNumber" = v_mobile, c."altMobileNumber" = NULL, c."emailAddress" = v_email,
            c."riskCategory" = 'LOW', c."kycStatus" = p_kyc, c."kycDate" = v_kyc_date, c."lastRekycOn" = v_kyc_date,
            c."rekycDueOn" = TIMESTAMP '2030-12-31 00:00:00', c."branchId" = v_branch, c."status" = 'APPROVED', c."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "isIndividual", "ucic", "panType", "panCardNumber", "aadhaarNumber", "primaryMobileNumber",
            "emailAddress", "riskCategory", "kycStatus", "kycDate", "lastRekycOn", "rekycDueOn", "branchId", "status", "createdAt", "isDeleted")
            VALUES (p_id, 1, v_ucic, 'PAN', v_pan, v_aadhaar, v_mobile, v_email, 'LOW', p_kyc, v_kyc_date, v_kyc_date,
            TIMESTAMP '2030-12-31 00:00:00', v_branch, 'APPROVED', SYSTIMESTAMP, 0);

        MERGE INTO "INDIVIDUAL_CUSTOMERS" i USING (SELECT p_id AS id FROM dual) s ON (i."customerDetails_Id" = s.id)
        WHEN MATCHED THEN UPDATE SET i."salutation" = p_salutation, i."firstName" = p_first, i."middleName" = p_middle, i."lastName" = p_last,
            i."gender" = p_gender, i."dateOfBirth" = p_dob, i."nationality" = 'Indian', i."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customerDetails_Id", "salutation", "firstName", "middleName", "lastName", "gender",
            "dateOfBirth", "nationality", "isDeleted")
            VALUES (v_row_id, p_id, p_salutation, p_first, p_middle, p_last, p_gender, p_dob, 'Indian', 0);

        MERGE INTO "CUSTOMER_ADDRESS_DETAILS" d USING (SELECT v_row_id AS id FROM dual) s ON (d."id" = s.id)
        WHEN MATCHED THEN UPDATE SET d."addressLine1" = p_address, d."addressLine2" = p_area, d."cityName" = 'Pune',
            d."stateName" = 'Maharashtra', d."countryName" = 'India', d."pincodeName" = p_pincode, d."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "addressLine1", "addressLine2", "cityName", "stateName", "countryName",
            "pincodeName", "createdAt", "isDeleted")
            VALUES (v_row_id, p_id, p_address, p_area, 'Pune', 'Maharashtra', 'India', p_pincode, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT" a USING (SELECT p_id AS id FROM dual) s ON (a."id" = s.id)
        WHEN MATCHED THEN UPDATE SET a."accountNumber" = v_acno, a."accountCode" = v_accode, a."branch_Id" = v_branch,
            a."scheme_Id" = v_scheme, a."generalLedger_Id" = v_gl_id, a."currentStatus" = 0, a."dateOfOpening" = p_opened,
            a."actualBalance" = p_balance, a."shadowBalance" = p_balance, a."ucic" = v_ucic, a."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "accountNumber", "accountCode", "branch_Id", "scheme_Id", "generalLedger_Id", "currentStatus",
            "dateOfOpening", "actualBalance", "shadowBalance", "ucic", "createdAt", "isDeleted")
            VALUES (p_id, v_acno, v_accode, v_branch, v_scheme, v_gl_id, 0, p_opened, p_balance, p_balance, v_ucic, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT_CUSTOMER" ac USING (SELECT p_id AS id FROM dual) s ON (ac."id" = s.id)
        WHEN MATCHED THEN UPDATE SET ac."customer_Id" = p_id, ac."account_Id" = p_id, ac."customerAccountRelationshipType" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "account_Id", "customerAccountRelationshipType") VALUES (p_id, p_id, p_id, 0);

        IF p_id = c_id THEN
            v_bal := p_balance;
        END IF;
        DBMS_OUTPUT.PUT_LINE('Customer ' || p_id || ': ' || p_salutation || ' ' || p_first || ' ' || p_middle || ' ' || p_last ||
            ', UCIC ' || v_ucic || ', account ' || v_acno || ', opened ' || p_opened || ', GL id ' || NVL(TO_CHAR(v_gl_id), 'none (scheme has no GL)'));
    END;

    -- Writes TRANSACTIONS, and FRM_TXN_24H too when the row is from the last 24 hours (that table holds only 24 hours;
    -- same mapping as FrmTxn24hPurgeJob). A trigger row is also queued as an API call, printed at the end.
    -- type 0 Credit / 1 Debit | mode 0 Cash, 1 Cheque, 4 NEFT, 5 RTGS, 6 IMPS, 7 UPI, 8 Card
    -- channel 0 Branch, 1 ATM, 3 Clearing, 4 EChannel, 6 POS | category 0 Withdrawal, 1 Deposit, 4 Transfer
    PROCEDURE txn(p_at DATE, p_type NUMBER, p_mode NUMBER, p_channel NUMBER, p_category NUMBER, p_amount NUMBER,
                  p_narration VARCHAR2, p_trigger BOOLEAN DEFAULT FALSE) IS
    BEGIN
        v_bal := v_bal + CASE p_type WHEN 0 THEN p_amount ELSE -p_amount END;
        INSERT INTO "TRANSACTIONS" ("id", "referenceNumber", "type", "category", "amount", "runningBalance", "status",
            "currency", "transactionDateTime", "valueDateTime", "narration", "channel", "modeOfTransaction",
            "account_Id", "customer_Id", "branch_Id", "isReversed", "isDeleted")
        VALUES (v_id, 'FLT' || v_id, p_type, p_category, p_amount, v_bal, 'SUCCESS', 'INR', p_at, p_at, p_narration,
            p_channel, p_mode, c_id, c_id, v_branch, 0, 0);

        IF p_at > v_now - 1 THEN
            INSERT INTO "FRM_TXN_24H" ("Id", "account_Id", "customer_Id", "transactionDateTime", "amount", "type",
                "modeOfTransaction", "channel", "category", "flags")
            VALUES (v_id, c_id, c_id, p_at, p_amount, CASE p_type WHEN 0 THEN 'Credit' ELSE 'Debit' END,
                CASE WHEN UPPER(p_narration) LIKE '%BY CASH%' THEN 0 ELSE p_mode END, p_channel, p_category, 0);
            v_n := v_n + 1;
        END IF;

        IF p_trigger THEN
            v_json := '{"transactionId":' || v_id || ',"referenceNumber":"FLT' || v_id || '","account_Id":' || c_id ||
                ',"customer_Id":' || c_id || ',"branch_Id":' || v_branch || ',"type":' || p_type ||
                ',"modeOfTransaction":' || p_mode || ',"channel":' || p_channel || ',"category":' || p_category ||
                ',"amount":' || p_amount ||
                ',"transactionDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"valueDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"narration":"' || p_narration || '"}';
            v_payloads := v_payloads || v_json || CHR(10);
            v_calls := v_calls || 'Invoke-RestMethod -Method Post -Uri ''' || v_url ||
                ''' -Headers @{Authorization=''Bearer live-test''} -ContentType ''application/json'' -Body ''' ||
                v_json || ''' | ConvertTo-Json -Depth 6' || CHR(10);
        END IF;
        v_id := v_id + 1;
    END;
BEGIN
    -- New ids every run: the next free block of 100 in this rule's own range, so rules never collide with each other,
    -- with real transactions, or with an earlier alert of this rule.
    SELECT GREATEST(
             NVL((SELECT MAX("id") FROM "TRANSACTIONS" WHERE "id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("Id") FROM "FRM_TXN_24H" WHERE "Id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("sourceRecordId") FROM "FRM_ALERT_GENERATED_FOR_DATA" WHERE "sourceRecordId" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1))
      INTO v_id FROM dual;
    v_id := (TRUNC(v_id / 100) + 1) * 100 + 1;
    IF v_id > c_id_from + 99900 THEN
        RAISE_APPLICATION_ERROR(-20002, 'Transaction id range of this rule is used up. Nothing changed.');
    END IF;

    setup(c_id, 'Mr', 'Tushar', 'Hemant', 'Wagh', 'MALE', '1989-09-15',
          'Flat 11, Shivam Heights', 'Pimple Saudagar', '411027', p_opened => '2020-06-01', p_kyc => 'PENDING');
    txn(v_now, 0, 4, 4, 4, 5000, 'NEFT CR FLT KYC');
    txn(v_now, 1, 7, 4, 4, 3000, 'UPI DR FLT KYC');
    txn(v_now, 1, 7, 4, 4, 2000, 'UPI DR FLT KYC', TRUE);

    UPDATE "ACCOUNT" SET "actualBalance" = v_bal, "shadowBalance" = v_bal WHERE "id" = c_id;

    COMMIT;

    DBMS_OUTPUT.PUT_LINE('A3.1: TRANSACTIONS written for customer/account ' || c_id || ' at ' || TO_CHAR(v_now, 'YYYY-MM-DD HH24:MI'));
    DBMS_OUTPUT.PUT_LINE('FRM_TXN_24H: ' || v_n || ' row(s) of the last 24 hours written, incl. the trigger. FrmTxn24hPurgeJob is not needed.');
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 1 - run cron job(s): FrmCustomerSummaryJob (KYC step, full rebuild every run)');
    DBMS_OUTPUT.PUT_LINE('STEP 2 - check the data:');
    DBMS_OUTPUT.PUT_LINE('  SELECT "kycBad" FROM "FRM_CUSTOMER_SUMMARY" WHERE "customer_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected 1');
    DBMS_OUTPUT.PUT_LINE('  SELECT COUNT(*) FROM "FRM_TXN_24H" WHERE "customer_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected ' || v_n);
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 3 - send to the live API. Postman body with the exact id and time of this run (one line = one request):');
    DBMS_OUTPUT.PUT_LINE(v_payloads);
    DBMS_OUTPUT.PUT_LINE('or the same in PowerShell:');
    DBMS_OUTPUT.PUT_LINE(v_calls);
END;
/

/*
A12.8 New account unusual pattern
Rule key   : newAccountManyTransactionsInFirstNDays
Parameters : LastNDays = 30
Condition  : >= 20   (test values, not bank thresholds)

1. Run this block.
2. Job: Account summary job (FrmAccountSummaryJob). The rule must already be live
3. Send the body below in Postman, any time on the same day.
   POST http://localhost:5007/common/frm/live-alerts/evaluate-transaction   (header Authorization: Bearer live-test)
Expected   : alert. 12 before today + 8 today + 1 = 21

POSTMAN BODY:
{
    "transactionId": 1600411001,
    "referenceNumber": "FLT1600411001",
    "account_Id": 411,
    "customer_Id": 411,
    "branch_Id": 201,
    "type": 1,
    "category": 4,
    "amount": 1000,
    "transactionDateTime": "2026-12-24T23:51:00",
    "valueDateTime": "2026-12-24T23:51:00",
    "modeOfTransaction": 7,
    "channel": 4,
    "narration": "UPI DR FLT NAT"
}

The rows of this block are dated 23:50 of the day you run it, so the body (23:51) always matches.
On another day: change 2026-12-24 in the body to that day.
To raise another alert: run the block again and increase transactionId by 1 (an id that already raised an alert is ignored).
*/
DECLARE
    v_now    DATE          := TRUNC(SYSDATE) + 23/24 + 50/1440;   -- rows are dated 23:50 of today, so the fixed 23:51 body in the comment matches
    v_branch NUMBER        := 201;
    v_scheme NUMBER        := 2;
    v_url    VARCHAR2(200) := 'http://localhost:5007/common/frm/live-alerts/evaluate-transaction';
    c_id     CONSTANT NUMBER := 411;   -- customer id = account id of the customer that transacts
    v_first  NUMBER;
    v_id     NUMBER;
    v_bad    NUMBER;
    v_ts     DATE;
    v_slot   NUMBER;
    v_n      NUMBER := 0;   -- rows written to FRM_TXN_24H
    v_sum1   NUMBER;
    v_cnt1   NUMBER;
    v_sum2   NUMBER;
    v_cnt2   NUMBER;
    v_calls  VARCHAR2(32767);
    v_json   VARCHAR2(4000);
    v_payloads VARCHAR2(32767);
    c_id_from CONSTANT NUMBER := 1500000000 + c_id * 100000;   -- this rule's own transaction id range (100000 ids)
    v_bal    NUMBER := 0;   -- running balance of c_id

    -- Customer, name, address, account and link for id p_id. Also removes this customer's earlier test TRANSACTIONS and FRM_TXN_24H rows.
    -- UCIC = 8000000 + id. Account number = branch code + GL head (3) + account code (6), as the Data-Mapper builds it.
    -- PAN (ZZZP.), Aadhaar (starts with 1), email (example.com) and address are dummy values of valid length.
    PROCEDURE setup(p_id NUMBER, p_salutation VARCHAR2, p_first VARCHAR2, p_middle VARCHAR2, p_last VARCHAR2,
                    p_gender VARCHAR2, p_dob VARCHAR2, p_address VARCHAR2, p_area VARCHAR2, p_pincode VARCHAR2,
                    p_opened VARCHAR2 DEFAULT '2021-06-14', p_balance NUMBER DEFAULT 150000,
                    p_pan_missing BOOLEAN DEFAULT FALSE, p_kyc VARCHAR2 DEFAULT 'COMPLETED', p_mobile VARCHAR2 DEFAULT NULL) IS
        v_old_ucic VARCHAR2(20)  := 'FLTC' || TO_CHAR(p_id, 'FM0000');   -- UCIC written by the older version of these scripts
        v_ucic     VARCHAR2(20)  := TO_CHAR(8000000 + p_id);
        v_accode   VARCHAR2(20)  := TO_CHAR(900000 + p_id);
        v_mobile   VARCHAR2(10)  := NVL(p_mobile, '90000' || TO_CHAR(p_id, 'FM00000'));
        v_aadhaar  VARCHAR2(12)  := '1000' || TO_CHAR(p_id, 'FM00000000');
        v_email    VARCHAR2(100) := LOWER(p_first || '.' || p_last) || '@example.com';
        v_row_id   NUMBER        := 9800000 + p_id;                      -- id of the name and address rows
        v_pan      VARCHAR2(10);
        v_kyc_date DATE;
        v_br_code  VARCHAR2(20);
        v_gl_id    NUMBER;
        v_gl_head  VARCHAR2(20);
        v_acno     VARCHAR2(40);
    BEGIN
        IF NOT p_pan_missing THEN
            v_pan := 'ZZZP' || UPPER(SUBSTR(p_last, 1, 1)) || TO_CHAR(p_id, 'FM0000') || 'Z';
        END IF;
        IF p_kyc = 'COMPLETED' THEN
            v_kyc_date := TO_DATE(p_opened, 'YYYY-MM-DD');
        END IF;

        SELECT MAX(REGEXP_SUBSTR("code", '[0-9]+')) INTO v_br_code FROM "BRANCH" WHERE "id" = v_branch;
        SELECT MAX(g."id"), MAX(TO_CHAR(g."accountHead")) INTO v_gl_id, v_gl_head
          FROM "SCHEME" s JOIN "GENERAL_LEDGER" g ON g."id" = s."generalLedger_Id" WHERE s."id" = v_scheme;
        v_br_code := NVL(v_br_code, TO_CHAR(v_branch));
        v_gl_head := NVL(v_gl_head, TO_CHAR(v_scheme));
        v_acno := LPAD(v_br_code, GREATEST(LENGTH(v_br_code), 2), '0') || LPAD(v_gl_head, GREATEST(LENGTH(v_gl_head), 3), '0') || v_accode;

        SELECT COUNT(*) INTO v_bad FROM dual WHERE
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT_CUSTOMER" WHERE "id" = p_id AND (NVL("account_Id", -1) <> p_id OR NVL("customer_Id", -1) <> p_id)) OR
            EXISTS (SELECT 1 FROM "INDIVIDUAL_CUSTOMERS" WHERE "id" = v_row_id AND "customerDetails_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_ADDRESS_DETAILS" WHERE "id" = v_row_id AND "customer_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "ucic" = v_ucic AND "id" <> p_id) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "accountNumber" = v_acno AND "id" <> p_id);
        IF v_bad > 0 THEN
            RAISE_APPLICATION_ERROR(-20001, 'Id ' || p_id || ', UCIC ' || v_ucic || ' or account number ' || v_acno || ' belongs to another customer/account. Change the id. Nothing changed.');
        END IF;

        DELETE FROM "TRANSACTIONS" WHERE "customer_Id" = p_id AND "referenceNumber" LIKE 'FLT%';
        DELETE FROM "FRM_TXN_24H" WHERE "customer_Id" = p_id OR "account_Id" = p_id;

        MERGE INTO "CUSTOMER_DETAILS" c USING (SELECT p_id AS id FROM dual) s ON (c."id" = s.id)
        WHEN MATCHED THEN UPDATE SET c."isIndividual" = 1, c."ucic" = v_ucic, c."panType" = 'PAN', c."panCardNumber" = v_pan,
            c."aadhaarNumber" = v_aadhaar, c."primaryMobileNumber" = v_mobile, c."altMobileNumber" = NULL, c."emailAddress" = v_email,
            c."riskCategory" = 'LOW', c."kycStatus" = p_kyc, c."kycDate" = v_kyc_date, c."lastRekycOn" = v_kyc_date,
            c."rekycDueOn" = TIMESTAMP '2030-12-31 00:00:00', c."branchId" = v_branch, c."status" = 'APPROVED', c."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "isIndividual", "ucic", "panType", "panCardNumber", "aadhaarNumber", "primaryMobileNumber",
            "emailAddress", "riskCategory", "kycStatus", "kycDate", "lastRekycOn", "rekycDueOn", "branchId", "status", "createdAt", "isDeleted")
            VALUES (p_id, 1, v_ucic, 'PAN', v_pan, v_aadhaar, v_mobile, v_email, 'LOW', p_kyc, v_kyc_date, v_kyc_date,
            TIMESTAMP '2030-12-31 00:00:00', v_branch, 'APPROVED', SYSTIMESTAMP, 0);

        MERGE INTO "INDIVIDUAL_CUSTOMERS" i USING (SELECT p_id AS id FROM dual) s ON (i."customerDetails_Id" = s.id)
        WHEN MATCHED THEN UPDATE SET i."salutation" = p_salutation, i."firstName" = p_first, i."middleName" = p_middle, i."lastName" = p_last,
            i."gender" = p_gender, i."dateOfBirth" = p_dob, i."nationality" = 'Indian', i."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customerDetails_Id", "salutation", "firstName", "middleName", "lastName", "gender",
            "dateOfBirth", "nationality", "isDeleted")
            VALUES (v_row_id, p_id, p_salutation, p_first, p_middle, p_last, p_gender, p_dob, 'Indian', 0);

        MERGE INTO "CUSTOMER_ADDRESS_DETAILS" d USING (SELECT v_row_id AS id FROM dual) s ON (d."id" = s.id)
        WHEN MATCHED THEN UPDATE SET d."addressLine1" = p_address, d."addressLine2" = p_area, d."cityName" = 'Pune',
            d."stateName" = 'Maharashtra', d."countryName" = 'India', d."pincodeName" = p_pincode, d."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "addressLine1", "addressLine2", "cityName", "stateName", "countryName",
            "pincodeName", "createdAt", "isDeleted")
            VALUES (v_row_id, p_id, p_address, p_area, 'Pune', 'Maharashtra', 'India', p_pincode, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT" a USING (SELECT p_id AS id FROM dual) s ON (a."id" = s.id)
        WHEN MATCHED THEN UPDATE SET a."accountNumber" = v_acno, a."accountCode" = v_accode, a."branch_Id" = v_branch,
            a."scheme_Id" = v_scheme, a."generalLedger_Id" = v_gl_id, a."currentStatus" = 0, a."dateOfOpening" = p_opened,
            a."actualBalance" = p_balance, a."shadowBalance" = p_balance, a."ucic" = v_ucic, a."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "accountNumber", "accountCode", "branch_Id", "scheme_Id", "generalLedger_Id", "currentStatus",
            "dateOfOpening", "actualBalance", "shadowBalance", "ucic", "createdAt", "isDeleted")
            VALUES (p_id, v_acno, v_accode, v_branch, v_scheme, v_gl_id, 0, p_opened, p_balance, p_balance, v_ucic, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT_CUSTOMER" ac USING (SELECT p_id AS id FROM dual) s ON (ac."id" = s.id)
        WHEN MATCHED THEN UPDATE SET ac."customer_Id" = p_id, ac."account_Id" = p_id, ac."customerAccountRelationshipType" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "account_Id", "customerAccountRelationshipType") VALUES (p_id, p_id, p_id, 0);

        IF p_id = c_id THEN
            v_bal := p_balance;
        END IF;
        DBMS_OUTPUT.PUT_LINE('Customer ' || p_id || ': ' || p_salutation || ' ' || p_first || ' ' || p_middle || ' ' || p_last ||
            ', UCIC ' || v_ucic || ', account ' || v_acno || ', opened ' || p_opened || ', GL id ' || NVL(TO_CHAR(v_gl_id), 'none (scheme has no GL)'));
    END;

    -- Writes TRANSACTIONS, and FRM_TXN_24H too when the row is from the last 24 hours (that table holds only 24 hours;
    -- same mapping as FrmTxn24hPurgeJob). A trigger row is also queued as an API call, printed at the end.
    -- type 0 Credit / 1 Debit | mode 0 Cash, 1 Cheque, 4 NEFT, 5 RTGS, 6 IMPS, 7 UPI, 8 Card
    -- channel 0 Branch, 1 ATM, 3 Clearing, 4 EChannel, 6 POS | category 0 Withdrawal, 1 Deposit, 4 Transfer
    PROCEDURE txn(p_at DATE, p_type NUMBER, p_mode NUMBER, p_channel NUMBER, p_category NUMBER, p_amount NUMBER,
                  p_narration VARCHAR2, p_trigger BOOLEAN DEFAULT FALSE) IS
    BEGIN
        v_bal := v_bal + CASE p_type WHEN 0 THEN p_amount ELSE -p_amount END;
        INSERT INTO "TRANSACTIONS" ("id", "referenceNumber", "type", "category", "amount", "runningBalance", "status",
            "currency", "transactionDateTime", "valueDateTime", "narration", "channel", "modeOfTransaction",
            "account_Id", "customer_Id", "branch_Id", "isReversed", "isDeleted")
        VALUES (v_id, 'FLT' || v_id, p_type, p_category, p_amount, v_bal, 'SUCCESS', 'INR', p_at, p_at, p_narration,
            p_channel, p_mode, c_id, c_id, v_branch, 0, 0);

        IF p_at > v_now - 1 THEN
            INSERT INTO "FRM_TXN_24H" ("Id", "account_Id", "customer_Id", "transactionDateTime", "amount", "type",
                "modeOfTransaction", "channel", "category", "flags")
            VALUES (v_id, c_id, c_id, p_at, p_amount, CASE p_type WHEN 0 THEN 'Credit' ELSE 'Debit' END,
                CASE WHEN UPPER(p_narration) LIKE '%BY CASH%' THEN 0 ELSE p_mode END, p_channel, p_category, 0);
            v_n := v_n + 1;
        END IF;

        IF p_trigger THEN
            v_json := '{"transactionId":' || v_id || ',"referenceNumber":"FLT' || v_id || '","account_Id":' || c_id ||
                ',"customer_Id":' || c_id || ',"branch_Id":' || v_branch || ',"type":' || p_type ||
                ',"modeOfTransaction":' || p_mode || ',"channel":' || p_channel || ',"category":' || p_category ||
                ',"amount":' || p_amount ||
                ',"transactionDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"valueDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"narration":"' || p_narration || '"}';
            v_payloads := v_payloads || v_json || CHR(10);
            v_calls := v_calls || 'Invoke-RestMethod -Method Post -Uri ''' || v_url ||
                ''' -Headers @{Authorization=''Bearer live-test''} -ContentType ''application/json'' -Body ''' ||
                v_json || ''' | ConvertTo-Json -Depth 6' || CHR(10);
        END IF;
        v_id := v_id + 1;
    END;
BEGIN
    -- New ids every run: the next free block of 100 in this rule's own range, so rules never collide with each other,
    -- with real transactions, or with an earlier alert of this rule.
    SELECT GREATEST(
             NVL((SELECT MAX("id") FROM "TRANSACTIONS" WHERE "id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("Id") FROM "FRM_TXN_24H" WHERE "Id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("sourceRecordId") FROM "FRM_ALERT_GENERATED_FOR_DATA" WHERE "sourceRecordId" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1))
      INTO v_id FROM dual;
    v_id := (TRUNC(v_id / 100) + 1) * 100 + 1;
    IF v_id > c_id_from + 99900 THEN
        RAISE_APPLICATION_ERROR(-20002, 'Transaction id range of this rule is used up. Nothing changed.');
    END IF;

    setup(c_id, 'Ms', 'Pooja', 'Ramesh', 'Gaikwad', 'FEMALE', '1999-09-30',
          'Flat 8, Laxmi Residency', 'Dhankawadi', '411043', p_opened => TO_CHAR(TRUNC(v_now) - 3, 'YYYY-MM-DD'), p_balance => 0);
    v_first := v_id;
    txn(v_now - 2, 0, 7, 4, 4, 10000, 'UPI CR FLT NAT');
    txn(v_now - 2, 1, 7, 4, 4, 5000, 'UPI DR FLT NAT');
    txn(v_now - 2, 0, 7, 4, 4, 10000, 'UPI CR FLT NAT');
    txn(v_now - 2, 1, 7, 4, 4, 5000, 'UPI DR FLT NAT');
    txn(v_now - 2, 0, 7, 4, 4, 10000, 'UPI CR FLT NAT');
    txn(v_now - 2, 1, 7, 4, 4, 5000, 'UPI DR FLT NAT');
    txn(v_now - 1, 0, 7, 4, 4, 10000, 'UPI CR FLT NAT');
    txn(v_now - 1, 1, 7, 4, 4, 5000, 'UPI DR FLT NAT');
    txn(v_now - 1, 0, 7, 4, 4, 10000, 'UPI CR FLT NAT');
    txn(v_now - 1, 1, 7, 4, 4, 5000, 'UPI DR FLT NAT');
    txn(v_now - 1, 0, 7, 4, 4, 10000, 'UPI CR FLT NAT');
    txn(v_now - 1, 1, 7, 4, 4, 5000, 'UPI DR FLT NAT');
    txn(v_now, 0, 7, 4, 4, 3000, 'UPI CR FLT NAT');
    txn(v_now, 1, 7, 4, 4, 1000, 'UPI DR FLT NAT');
    txn(v_now, 0, 7, 4, 4, 3000, 'UPI CR FLT NAT');
    txn(v_now, 1, 7, 4, 4, 1000, 'UPI DR FLT NAT');
    txn(v_now, 0, 7, 4, 4, 3000, 'UPI CR FLT NAT');
    txn(v_now, 1, 7, 4, 4, 1000, 'UPI DR FLT NAT');
    txn(v_now, 0, 7, 4, 4, 3000, 'UPI CR FLT NAT');
    txn(v_now, 1, 7, 4, 4, 1000, 'UPI DR FLT NAT', TRUE);

    UPDATE "ACCOUNT" SET "actualBalance" = v_bal, "shadowBalance" = v_bal WHERE "id" = c_id;

    COMMIT;

    DBMS_OUTPUT.PUT_LINE('A12.8: TRANSACTIONS written for customer/account ' || c_id || ' at ' || TO_CHAR(v_now, 'YYYY-MM-DD HH24:MI'));
    DBMS_OUTPUT.PUT_LINE('FRM_TXN_24H: ' || v_n || ' row(s) of the last 24 hours written, incl. the trigger. FrmTxn24hPurgeJob is not needed.');
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 1 - run cron job(s): FrmAccountSummaryJob (a new-account rule must be active today; it recounts on every run, no RESET needed)');
    DBMS_OUTPUT.PUT_LINE('STEP 2 - check the data:');
    DBMS_OUTPUT.PUT_LINE('  SELECT "newAcctCreditSum", "newAcctCreditCount", "newAcctDebitSum", "newAcctDebitCount", "newAcctFirstTxnId" FROM "FRM_ACCOUNT_SUMMARY" WHERE "account_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected 60000, 6, 30000, 6, ' || v_first);
    DBMS_OUTPUT.PUT_LINE('  SELECT COUNT(*) FROM "FRM_TXN_24H" WHERE "account_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected ' || v_n);
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 3 - send to the live API. Postman body with the exact id and time of this run (one line = one request):');
    DBMS_OUTPUT.PUT_LINE(v_payloads);
    DBMS_OUTPUT.PUT_LINE('or the same in PowerShell:');
    DBMS_OUTPUT.PUT_LINE(v_calls);
END;
/

/*
A12.4 Rapid multiple transactions
Rule key   : rapidMultipleTransactionsInLastNMinutes
Parameters : LastNMinutes = 10
Condition  : >= 5   (test values, not bank thresholds)

1. Run this block.
2. Job: none needed
3. Send the body below in Postman, any time on the same day.
   POST http://localhost:5007/common/frm/live-alerts/evaluate-transaction   (header Authorization: Bearer live-test)
Expected   : alert. 5 rows of the block (23:42 to 23:50) + 1 = 6

POSTMAN BODY:
{
    "transactionId": 1600404001,
    "referenceNumber": "FLT1600404001",
    "account_Id": 404,
    "customer_Id": 404,
    "branch_Id": 201,
    "type": 1,
    "category": 4,
    "amount": 1000,
    "transactionDateTime": "2026-12-24T23:51:00",
    "valueDateTime": "2026-12-24T23:51:00",
    "modeOfTransaction": 7,
    "channel": 4,
    "narration": "UPI DR FLT RAP"
}

The rows of this block are dated 23:50 of the day you run it, so the body (23:51) always matches.
On another day: change 2026-12-24 in the body to that day.
To raise another alert: run the block again and increase transactionId by 1 (an id that already raised an alert is ignored).
*/
DECLARE
    v_now    DATE          := TRUNC(SYSDATE) + 23/24 + 50/1440;   -- rows are dated 23:50 of today, so the fixed 23:51 body in the comment matches
    v_branch NUMBER        := 201;
    v_scheme NUMBER        := 2;
    v_url    VARCHAR2(200) := 'http://localhost:5007/common/frm/live-alerts/evaluate-transaction';
    c_id     CONSTANT NUMBER := 404;   -- customer id = account id of the customer that transacts
    v_id     NUMBER;
    v_bad    NUMBER;
    v_ts     DATE;
    v_slot   NUMBER;
    v_n      NUMBER := 0;   -- rows written to FRM_TXN_24H
    v_sum1   NUMBER;
    v_cnt1   NUMBER;
    v_sum2   NUMBER;
    v_cnt2   NUMBER;
    v_calls  VARCHAR2(32767);
    v_json   VARCHAR2(4000);
    v_payloads VARCHAR2(32767);
    c_id_from CONSTANT NUMBER := 1500000000 + c_id * 100000;   -- this rule's own transaction id range (100000 ids)
    v_bal    NUMBER := 0;   -- running balance of c_id

    -- Customer, name, address, account and link for id p_id. Also removes this customer's earlier test TRANSACTIONS and FRM_TXN_24H rows.
    -- UCIC = 8000000 + id. Account number = branch code + GL head (3) + account code (6), as the Data-Mapper builds it.
    -- PAN (ZZZP.), Aadhaar (starts with 1), email (example.com) and address are dummy values of valid length.
    PROCEDURE setup(p_id NUMBER, p_salutation VARCHAR2, p_first VARCHAR2, p_middle VARCHAR2, p_last VARCHAR2,
                    p_gender VARCHAR2, p_dob VARCHAR2, p_address VARCHAR2, p_area VARCHAR2, p_pincode VARCHAR2,
                    p_opened VARCHAR2 DEFAULT '2021-06-14', p_balance NUMBER DEFAULT 150000,
                    p_pan_missing BOOLEAN DEFAULT FALSE, p_kyc VARCHAR2 DEFAULT 'COMPLETED', p_mobile VARCHAR2 DEFAULT NULL) IS
        v_old_ucic VARCHAR2(20)  := 'FLTC' || TO_CHAR(p_id, 'FM0000');   -- UCIC written by the older version of these scripts
        v_ucic     VARCHAR2(20)  := TO_CHAR(8000000 + p_id);
        v_accode   VARCHAR2(20)  := TO_CHAR(900000 + p_id);
        v_mobile   VARCHAR2(10)  := NVL(p_mobile, '90000' || TO_CHAR(p_id, 'FM00000'));
        v_aadhaar  VARCHAR2(12)  := '1000' || TO_CHAR(p_id, 'FM00000000');
        v_email    VARCHAR2(100) := LOWER(p_first || '.' || p_last) || '@example.com';
        v_row_id   NUMBER        := 9800000 + p_id;                      -- id of the name and address rows
        v_pan      VARCHAR2(10);
        v_kyc_date DATE;
        v_br_code  VARCHAR2(20);
        v_gl_id    NUMBER;
        v_gl_head  VARCHAR2(20);
        v_acno     VARCHAR2(40);
    BEGIN
        IF NOT p_pan_missing THEN
            v_pan := 'ZZZP' || UPPER(SUBSTR(p_last, 1, 1)) || TO_CHAR(p_id, 'FM0000') || 'Z';
        END IF;
        IF p_kyc = 'COMPLETED' THEN
            v_kyc_date := TO_DATE(p_opened, 'YYYY-MM-DD');
        END IF;

        SELECT MAX(REGEXP_SUBSTR("code", '[0-9]+')) INTO v_br_code FROM "BRANCH" WHERE "id" = v_branch;
        SELECT MAX(g."id"), MAX(TO_CHAR(g."accountHead")) INTO v_gl_id, v_gl_head
          FROM "SCHEME" s JOIN "GENERAL_LEDGER" g ON g."id" = s."generalLedger_Id" WHERE s."id" = v_scheme;
        v_br_code := NVL(v_br_code, TO_CHAR(v_branch));
        v_gl_head := NVL(v_gl_head, TO_CHAR(v_scheme));
        v_acno := LPAD(v_br_code, GREATEST(LENGTH(v_br_code), 2), '0') || LPAD(v_gl_head, GREATEST(LENGTH(v_gl_head), 3), '0') || v_accode;

        SELECT COUNT(*) INTO v_bad FROM dual WHERE
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "id" = p_id AND NVL("ucic", ' ') NOT IN (v_ucic, v_old_ucic)) OR
            EXISTS (SELECT 1 FROM "ACCOUNT_CUSTOMER" WHERE "id" = p_id AND (NVL("account_Id", -1) <> p_id OR NVL("customer_Id", -1) <> p_id)) OR
            EXISTS (SELECT 1 FROM "INDIVIDUAL_CUSTOMERS" WHERE "id" = v_row_id AND "customerDetails_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_ADDRESS_DETAILS" WHERE "id" = v_row_id AND "customer_Id" <> p_id) OR
            EXISTS (SELECT 1 FROM "CUSTOMER_DETAILS" WHERE "ucic" = v_ucic AND "id" <> p_id) OR
            EXISTS (SELECT 1 FROM "ACCOUNT" WHERE "accountNumber" = v_acno AND "id" <> p_id);
        IF v_bad > 0 THEN
            RAISE_APPLICATION_ERROR(-20001, 'Id ' || p_id || ', UCIC ' || v_ucic || ' or account number ' || v_acno || ' belongs to another customer/account. Change the id. Nothing changed.');
        END IF;

        DELETE FROM "TRANSACTIONS" WHERE "customer_Id" = p_id AND "referenceNumber" LIKE 'FLT%';
        DELETE FROM "FRM_TXN_24H" WHERE "customer_Id" = p_id OR "account_Id" = p_id;

        MERGE INTO "CUSTOMER_DETAILS" c USING (SELECT p_id AS id FROM dual) s ON (c."id" = s.id)
        WHEN MATCHED THEN UPDATE SET c."isIndividual" = 1, c."ucic" = v_ucic, c."panType" = 'PAN', c."panCardNumber" = v_pan,
            c."aadhaarNumber" = v_aadhaar, c."primaryMobileNumber" = v_mobile, c."altMobileNumber" = NULL, c."emailAddress" = v_email,
            c."riskCategory" = 'LOW', c."kycStatus" = p_kyc, c."kycDate" = v_kyc_date, c."lastRekycOn" = v_kyc_date,
            c."rekycDueOn" = TIMESTAMP '2030-12-31 00:00:00', c."branchId" = v_branch, c."status" = 'APPROVED', c."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "isIndividual", "ucic", "panType", "panCardNumber", "aadhaarNumber", "primaryMobileNumber",
            "emailAddress", "riskCategory", "kycStatus", "kycDate", "lastRekycOn", "rekycDueOn", "branchId", "status", "createdAt", "isDeleted")
            VALUES (p_id, 1, v_ucic, 'PAN', v_pan, v_aadhaar, v_mobile, v_email, 'LOW', p_kyc, v_kyc_date, v_kyc_date,
            TIMESTAMP '2030-12-31 00:00:00', v_branch, 'APPROVED', SYSTIMESTAMP, 0);

        MERGE INTO "INDIVIDUAL_CUSTOMERS" i USING (SELECT p_id AS id FROM dual) s ON (i."customerDetails_Id" = s.id)
        WHEN MATCHED THEN UPDATE SET i."salutation" = p_salutation, i."firstName" = p_first, i."middleName" = p_middle, i."lastName" = p_last,
            i."gender" = p_gender, i."dateOfBirth" = p_dob, i."nationality" = 'Indian', i."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customerDetails_Id", "salutation", "firstName", "middleName", "lastName", "gender",
            "dateOfBirth", "nationality", "isDeleted")
            VALUES (v_row_id, p_id, p_salutation, p_first, p_middle, p_last, p_gender, p_dob, 'Indian', 0);

        MERGE INTO "CUSTOMER_ADDRESS_DETAILS" d USING (SELECT v_row_id AS id FROM dual) s ON (d."id" = s.id)
        WHEN MATCHED THEN UPDATE SET d."addressLine1" = p_address, d."addressLine2" = p_area, d."cityName" = 'Pune',
            d."stateName" = 'Maharashtra', d."countryName" = 'India', d."pincodeName" = p_pincode, d."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "addressLine1", "addressLine2", "cityName", "stateName", "countryName",
            "pincodeName", "createdAt", "isDeleted")
            VALUES (v_row_id, p_id, p_address, p_area, 'Pune', 'Maharashtra', 'India', p_pincode, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT" a USING (SELECT p_id AS id FROM dual) s ON (a."id" = s.id)
        WHEN MATCHED THEN UPDATE SET a."accountNumber" = v_acno, a."accountCode" = v_accode, a."branch_Id" = v_branch,
            a."scheme_Id" = v_scheme, a."generalLedger_Id" = v_gl_id, a."currentStatus" = 0, a."dateOfOpening" = p_opened,
            a."actualBalance" = p_balance, a."shadowBalance" = p_balance, a."ucic" = v_ucic, a."isDeleted" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "accountNumber", "accountCode", "branch_Id", "scheme_Id", "generalLedger_Id", "currentStatus",
            "dateOfOpening", "actualBalance", "shadowBalance", "ucic", "createdAt", "isDeleted")
            VALUES (p_id, v_acno, v_accode, v_branch, v_scheme, v_gl_id, 0, p_opened, p_balance, p_balance, v_ucic, SYSTIMESTAMP, 0);

        MERGE INTO "ACCOUNT_CUSTOMER" ac USING (SELECT p_id AS id FROM dual) s ON (ac."id" = s.id)
        WHEN MATCHED THEN UPDATE SET ac."customer_Id" = p_id, ac."account_Id" = p_id, ac."customerAccountRelationshipType" = 0
        WHEN NOT MATCHED THEN INSERT ("id", "customer_Id", "account_Id", "customerAccountRelationshipType") VALUES (p_id, p_id, p_id, 0);

        IF p_id = c_id THEN
            v_bal := p_balance;
        END IF;
        DBMS_OUTPUT.PUT_LINE('Customer ' || p_id || ': ' || p_salutation || ' ' || p_first || ' ' || p_middle || ' ' || p_last ||
            ', UCIC ' || v_ucic || ', account ' || v_acno || ', opened ' || p_opened || ', GL id ' || NVL(TO_CHAR(v_gl_id), 'none (scheme has no GL)'));
    END;

    -- Writes TRANSACTIONS, and FRM_TXN_24H too when the row is from the last 24 hours (that table holds only 24 hours;
    -- same mapping as FrmTxn24hPurgeJob). A trigger row is also queued as an API call, printed at the end.
    -- type 0 Credit / 1 Debit | mode 0 Cash, 1 Cheque, 4 NEFT, 5 RTGS, 6 IMPS, 7 UPI, 8 Card
    -- channel 0 Branch, 1 ATM, 3 Clearing, 4 EChannel, 6 POS | category 0 Withdrawal, 1 Deposit, 4 Transfer
    PROCEDURE txn(p_at DATE, p_type NUMBER, p_mode NUMBER, p_channel NUMBER, p_category NUMBER, p_amount NUMBER,
                  p_narration VARCHAR2, p_trigger BOOLEAN DEFAULT FALSE) IS
    BEGIN
        v_bal := v_bal + CASE p_type WHEN 0 THEN p_amount ELSE -p_amount END;
        INSERT INTO "TRANSACTIONS" ("id", "referenceNumber", "type", "category", "amount", "runningBalance", "status",
            "currency", "transactionDateTime", "valueDateTime", "narration", "channel", "modeOfTransaction",
            "account_Id", "customer_Id", "branch_Id", "isReversed", "isDeleted")
        VALUES (v_id, 'FLT' || v_id, p_type, p_category, p_amount, v_bal, 'SUCCESS', 'INR', p_at, p_at, p_narration,
            p_channel, p_mode, c_id, c_id, v_branch, 0, 0);

        IF p_at > v_now - 1 THEN
            INSERT INTO "FRM_TXN_24H" ("Id", "account_Id", "customer_Id", "transactionDateTime", "amount", "type",
                "modeOfTransaction", "channel", "category", "flags")
            VALUES (v_id, c_id, c_id, p_at, p_amount, CASE p_type WHEN 0 THEN 'Credit' ELSE 'Debit' END,
                CASE WHEN UPPER(p_narration) LIKE '%BY CASH%' THEN 0 ELSE p_mode END, p_channel, p_category, 0);
            v_n := v_n + 1;
        END IF;

        IF p_trigger THEN
            v_json := '{"transactionId":' || v_id || ',"referenceNumber":"FLT' || v_id || '","account_Id":' || c_id ||
                ',"customer_Id":' || c_id || ',"branch_Id":' || v_branch || ',"type":' || p_type ||
                ',"modeOfTransaction":' || p_mode || ',"channel":' || p_channel || ',"category":' || p_category ||
                ',"amount":' || p_amount ||
                ',"transactionDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"valueDateTime":"' || TO_CHAR(p_at, 'YYYY-MM-DD"T"HH24:MI:SS') || '"' ||
                ',"narration":"' || p_narration || '"}';
            v_payloads := v_payloads || v_json || CHR(10);
            v_calls := v_calls || 'Invoke-RestMethod -Method Post -Uri ''' || v_url ||
                ''' -Headers @{Authorization=''Bearer live-test''} -ContentType ''application/json'' -Body ''' ||
                v_json || ''' | ConvertTo-Json -Depth 6' || CHR(10);
        END IF;
        v_id := v_id + 1;
    END;
BEGIN
    -- New ids every run: the next free block of 100 in this rule's own range, so rules never collide with each other,
    -- with real transactions, or with an earlier alert of this rule.
    SELECT GREATEST(
             NVL((SELECT MAX("id") FROM "TRANSACTIONS" WHERE "id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("Id") FROM "FRM_TXN_24H" WHERE "Id" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1),
             NVL((SELECT MAX("sourceRecordId") FROM "FRM_ALERT_GENERATED_FOR_DATA" WHERE "sourceRecordId" BETWEEN c_id_from AND c_id_from + 99999), c_id_from - 1))
      INTO v_id FROM dual;
    v_id := (TRUNC(v_id / 100) + 1) * 100 + 1;
    IF v_id > c_id_from + 99900 THEN
        RAISE_APPLICATION_ERROR(-20002, 'Transaction id range of this rule is used up. Nothing changed.');
    END IF;

    setup(c_id, 'Mr', 'Vikram', 'Anil', 'Jadhav', 'MALE', '1992-07-08',
          'Row House 7, Sai Vihar', 'Hadapsar', '411028', p_opened => '2021-06-14');
    -- 4 transactions in the 10 minutes before the trigger; the trigger is the 5th.
    txn(v_now - 8/1440, 1, 7, 4, 4, 1000, 'UPI DR FLT RAP');
    txn(v_now - 6/1440, 0, 7, 4, 4, 1000, 'UPI CR FLT RAP');
    txn(v_now - 4/1440, 1, 7, 4, 4, 1000, 'UPI DR FLT RAP');
    txn(v_now - 2/1440, 1, 7, 4, 4, 1000, 'UPI DR FLT RAP');
    txn(v_now, 1, 7, 4, 4, 1000, 'UPI DR FLT RAP', TRUE);

    UPDATE "ACCOUNT" SET "actualBalance" = v_bal, "shadowBalance" = v_bal WHERE "id" = c_id;

    COMMIT;

    DBMS_OUTPUT.PUT_LINE('A12.4: TRANSACTIONS written for customer/account ' || c_id || ' at ' || TO_CHAR(v_now, 'YYYY-MM-DD HH24:MI'));
    DBMS_OUTPUT.PUT_LINE('FRM_TXN_24H: ' || v_n || ' row(s) of the last 24 hours written, incl. the trigger. FrmTxn24hPurgeJob is not needed.');
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 1 - no cron job needed');
    DBMS_OUTPUT.PUT_LINE('STEP 2 - check the data:');
    DBMS_OUTPUT.PUT_LINE('  SELECT COUNT(*) FROM "FRM_TXN_24H" WHERE "account_Id" = ' || c_id || ';');
    DBMS_OUTPUT.PUT_LINE('    expected ' || v_n);
    DBMS_OUTPUT.PUT_LINE('');
    DBMS_OUTPUT.PUT_LINE('STEP 3 - send to the live API. Postman body with the exact id and time of this run (one line = one request):');
    DBMS_OUTPUT.PUT_LINE(v_payloads);
    DBMS_OUTPUT.PUT_LINE('or the same in PowerShell:');
    DBMS_OUTPUT.PUT_LINE(v_calls);
END;
/
