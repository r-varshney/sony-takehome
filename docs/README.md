# Data Platform Take-Home — Rohit Varshney

## Overview

This submission covers all four sections of the take-home assessment. Everything is designed to be runnable with minimal setup — Terraform validates clean, the ingestion script runs locally with PySpark or on Databricks without modification, and the SQL executes against any Spark SQL / Databricks SQL warehouse.

---

## Repo Layout

```
infra/
  main.tf              — S3 buckets, KMS CMK, IAM roles, Budget, Config rules
  variables.tf         — All configurable inputs with sane defaults
  ci_github_actions.yml — GitHub Actions matrix for plan/apply per environment

pipelines/
  ingest_baseball.py   — PySpark ingestion script (all 5 tables, idempotent)
  cluster_policy.json  — Databricks cluster policy (cost + security guardrails)
  job.json             — Databricks Workflows job definition

sql/
  team_efficiency.sql  — Section D aggregate with sample output

finops/
  analysis.md          — Cost driver analysis, savings estimates, tag gaps
  pool_config.json     — Databricks Spot pool config

docs/
  README.md            — This file
```

---

## Section A: Infrastructure (Terraform)

### Architecture choices

**Two S3 buckets, one CMK:**
I used a single KMS Customer Managed Key shared across both buckets rather than one per bucket. The trade-off is slightly lower blast-radius isolation in exchange for simpler key management and lower KMS request costs. For a larger multi-tenant setup I'd separate keys per data tier.

**Bucket policies enforce TLS at the S3 layer**, not just at the IAM level. This catches any access path that bypasses IAM (e.g., pre-signed URLs from a misconfigured app).

**IAM least privilege:**
- The Databricks job role can *read* landing and *read+write* curated — nothing else. It can't delete from landing or touch any other bucket.
- The CI/CD role uses OIDC federation with GitHub Actions (no long-lived credentials). Its permissions are scoped to exactly the resource types Terraform needs to manage, with an `aws:RequestedRegion` condition to prevent accidental deployments to other regions.

**Lifecycle rules:**
- Landing: IA at 30 days, delete at 90. Raw CSVs are only needed for reprocessing within a reasonable window.
- Curated: IA at 90 days. Curated Delta tables are hot more often and may be queried interactively.

**AWS Config rules:**
I used the AWS-managed `S3_BUCKET_PUBLIC_READ_PROHIBITED` and `S3_BUCKET_PUBLIC_WRITE_PROHIBITED` rules. A production setup would also add `REQUIRED_TAGS` to catch untagged resources (the cost analysis found 4 untagged rows).

### How to run

```bash
cd infra/

# Initialize (update backend bucket name first)
terraform init \
  -backend-config="bucket=your-tf-state-bucket" \
  -backend-config="key=infra/terraform.tfstate" \
  -backend-config="region=us-west-2"

# Validate
terraform validate

# Plan
terraform plan \
  -var="environment=prod" \
  -var="budget_alert_email=your@email.com" \
  -out=tfplan

# Apply (CI only — don't run locally against prod)
terraform apply tfplan
```

### CI integration

`ci_github_actions.yml` runs a matrix job across `[dev, prod]` environments on every PR touching `infra/`. Plan output is posted as a PR comment. Apply only runs on merge to `main`. OIDC eliminates static AWS credentials in GitHub Secrets.

---

## Section B: Databricks Administration

### Cluster policy

`cluster_policy.json` enforces:
- Autotermination ≤ 15 min (default 10) — biggest single source of DBU waste
- Job clusters only — no all-purpose clusters via policy (prevents people spinning up long-lived interactive clusters and forgetting them)
- Node type allowlist: `i3.xlarge`, `i3.2xlarge`, `m5d.large`, `m5d.xlarge` — cost-effective with local NVMe, no 4XL+ instances
- DBR LTS 15.4 — stable runtime, avoids ML runtimes unless the job explicitly needs them
- `SINGLE_USER` data security mode — required for Unity Catalog row-level security

### Ingestion script: design decisions

**Schema handling:**
Batting and Salaries use explicit schemas — no schema inference. This means a new column in the source CSV won't silently change the Delta table schema. People, Schools, and CollegePlaying use `inferSchema` because their schemas are less critical and their fields are more volatile.

**Idempotency:**
First run: write with `overwrite` + `overwriteSchema`. Subsequent runs: `MERGE` on natural keys (e.g., `playerID + yearID + stint` for Batting). This means reruns produce identical output and don't create duplicates — safe for both scheduled jobs and manual reruns after failures.

**Partitioning:**
Batting and Salaries are partitioned by `yearID`. These are the two tables most likely to be queried with year filters, and they're large enough to benefit from partition pruning. People, Schools, and CollegePlaying are small enough that partitioning would just add overhead.

**DQ checks:**
Not-null assertions on key columns (if a playerID is null, the row is useless for any join). Year range check catches corrupt records or CSV encoding issues. Checks run *before* the Delta write, so bad data doesn't land in the curated zone.

### Unity Catalog structure (if enabled)

```
Catalog:  data_platform
  Schema: baseball
    Table: batting         (partitioned by yearID)
    Table: salaries        (partitioned by yearID)
    Table: people
    Table: schools
    Table: college_playing
  Schema: aggregates
    Table: team_efficiency (partitioned by yearID)
```

**Secrets:**
No credentials in code. S3 access uses the IAM instance profile attached to the Databricks job cluster. Any API keys or tokens (e.g., for an external source) would go in a Databricks Secret Scope backed by AWS Secrets Manager — referenced in notebooks as `dbutils.secrets.get("scope", "key")`.

---

## Section C: FinOps

See `finops/analysis.md` for full analysis. Summary:
- EC2 is 58% of spend and the main lever — Spot with fallback cuts dev costs ~70%
- Tag gaps on 4 rows break cost attribution; a `REQUIRED_TAGS` Config rule fixes this
- S3 lifecycle rules and cluster autotermination are already implemented
- Estimated savings: **$330–460/month (~22–31%)**

---

## Section D: ETL — Team Efficiency

See `sql/team_efficiency.sql`.

**Key design choices:**
1. **No double counting:** Batting is grouped on `(teamID, yearID)` across all stints. A player traded mid-season contributes to each team's row separately, which is correct — his July-December at-bats belong to the new team.
2. **Left join preserves pre-salary-era teams:** Teams before 1985 (when salary data begins) remain in the output with `NULL` payroll and `NULL` HR_per_Million rather than being dropped.
3. **NULLIF guards:** `NULLIF(AB, 0)` and `NULLIF(total_payroll, 0)` prevent divide-by-zero while keeping the logic readable.
4. **Singles clamp:** `GREATEST(H - doubles - triples - HR, 0)` handles a small number of rows where data artifacts could produce negative singles — without this, SLG can go above 1.0 for those rows.
5. **Stable ordering:** `ORDER BY yearID, teamID` ensures deterministic output on every run.

**Sample output verified locally using Python + CSV parsing — 2,955 total team-year rows.**

---

## Known Gaps and What I'd Do Next

1. **Terraform state locking:** The config assumes an S3 backend but doesn't configure DynamoDB for state locking. In a real multi-engineer environment I'd add the DynamoDB table.

2. **Data Catalog registration:** The ingestion script writes Delta directly to S3. With Unity Catalog enabled, I'd register each table via `spark.sql("CREATE TABLE ... LOCATION ...")` and add column-level comments for discovery.

3. **REQUIRED_TAGS Config rule:** Tag coverage gaps found in the cost data would be caught automatically with this rule, which I'd add to `main.tf`.

4. **Incremental loads:** The current ingestion does full table merges. For Batting (108k rows) this is fine, but for a production table growing daily I'd add a watermark — only process rows where `yearID >= last_processed_year` — using Delta's `RESTORE` or a checkpoint table.

5. **Data quality alerting:** Currently, DQ failures raise an exception and fail the job (which triggers the email alert in `job.json`). A production setup would write DQ results to a `dq_audit` table so you can track trends over time.

6. **Tests:** I'd add a `pytest` suite with a small synthetic dataset to validate the ingestion logic and DQ checks in CI, before any Databricks run.
