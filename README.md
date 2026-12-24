# FRM Live Alert Testing Tool

A collection of SQL scripts, JSON test queries, and PowerShell utilities for testing and validating Fraud Risk Management (FRM) live-alert rules.

## Features

- Prepare and regenerate FRM test data.
- Execute individual live-alert rule scenarios.
- Automate transaction submissions using PowerShell.
- Test live-alert API functionality.
- Validate fraud alert generation.

## Project Structure

| File / Folder | Description |
|---|---|
| `per_rule/` | Individual rule test scripts |
| `FRM_live_rule_queries.json` | Rule-wise test queries and API payloads |
| `FRM_live_rule_queries.sql` | Consolidated SQL scripts |
| `regenerate_live_rule_data.sql` | Regenerate FRM test data |
| `send_monday_transactions.ps1` | Automate transaction submissions |

## Prerequisites

- Oracle Database
- Oracle SQL Developer
- PowerShell
- FRM application and API access
- Postman (optional)

## Getting Started

**1. Clone the repository**

```bash
git clone https://github.com/kishal-utterwise/Frm-live-alert-testing-tool.git
```

**2. Navigate to the project**

```bash
cd Frm-live-alert-testing-tool
```

**3. Prepare test data**

Execute:

```text
regenerate_live_rule_data.sql
```

**4. Execute rule test scenarios**

Refer to `FRM_live_rule_queries.json` and execute the required SQL queries and API payloads.

**5. Automate transactions**

Run the PowerShell script:

```powershell
.\send_monday_transactions.ps1
```

## Important Notes

- Use only authorized development or QA environments.
- Review SQL scripts before execution.
- Use unique transaction IDs when rerunning test scenarios.
- Verify alert generation after transaction submission.

## Repository

[GitHub – FRM Live Alert Testing Tool](https://github.com/kishal-utterwise/Frm-live-alert-testing-tool)

---

**Purpose:** Simplify FRM live-alert rule testing, transaction automation, and alert validation.
