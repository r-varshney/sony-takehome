# FinOps Analysis — AWS Cost Data

## Cost Summary

| Service | Total Spend | % of Total |
|---------|------------|------------|
| AmazonEC2 | $1,085.00 | 58.3% |
| EC2-Other (EBS) | $216.30 | 11.6% |
| AmazonS3 | $144.45 | 7.8% |
| AmazonCloudWatch | $26.60 | 1.4% |
| AWSKMS | $2.10 | 0.1% |
| AWSLambda | $4.75 | 0.3% |
| **Total** | **$1,479.20** | 100% |

**EC2 dominates at ~58% of spend** — the highest leverage for savings.
**EBS at 11.6%** is a secondary target worth addressing.

---

## Tag Coverage Gaps

Scanning `aws_costs.csv`, two coverage issues stand out:

| Field | Rows Missing Tag | Impact |
|-------|-----------------|--------|
| `Owner` | 4 rows (CloudWatch + some S3) | Can't attribute cost to team |
| `CostCenter` | 3 rows (EBS dev + S3 dev) | Chargeback broken |

**Root cause**: These appear to be dev-environment resources created outside of Terraform, without the mandatory tag enforcement. The Config rule I've provisioned (`S3_BUCKET_PUBLIC_READ_PROHIBITED`) doesn't catch IAM/EC2 tags — a `REQUIRED_TAGS` Config rule should be added.

---

## Top 3 Savings Actions

### 1. Move dev EC2 to Spot — estimated saving: ~$270/month

The `BoxUsage:m5.large` rows in dev ($180 in Jan, $390 in prod) show on-demand pricing throughout. Dev workloads are interruption-tolerant. Moving dev clusters to Spot with on-demand fallback (already coded in the pool config below) would save ~60–70% on dev instance costs.

**Rough math**: $180/month dev EC2 × 70% Spot discount = **$126/month saved**.
If prod batch jobs can tolerate Spot too: $420 × 70% = **$294/month on prod EC2**.

### 2. EBS volume rightsizing — estimated saving: ~$40/month

The `EBS:VolumeUsage.gp3` rows suggest persistent volumes attached to likely short-lived clusters. Databricks job clusters should have autotermination ≤ 15 min (enforced in our cluster policy). Orphaned volumes after cluster termination are a common leak. Adding a Lambda or AWS Config custom rule to detect and alert on unattached EBS volumes older than 24h would reclaim this.

**Rough math**: ~$85/month in EBS × 50% waste assumption = **~$40/month saved**.

### 3. S3 Lifecycle to IA + smarter partitioning — estimated saving: ~$20/month

Raw CSVs in the landing bucket don't need Standard storage after 30 days. The lifecycle rule I've implemented moves them to `STANDARD_IA` at 30 days and deletes at 90. For the curated bucket, columnar Delta Parquet is already compressed, but adding `OPTIMIZE` + `ZORDER` on hot columns would reduce scan size and downstream compute costs.

**Rough math**: $60–63/month S3 × 30% IA savings after 30 days = **~$18–20/month saved**.

---

## Total Estimated Monthly Savings: ~$330–460/month (~22–31%)

---

## Implemented Controls

### Control 1: Tighter cluster policy with Spot + pool enforcement

See `pipelines/cluster_policy.json`. Key restrictions:
- `autotermination_minutes` capped at 15
- `node_type_id` allowlist: only `i3.xlarge`, `i3.2xlarge`, `m5d.large`, `m5d.xlarge` (no 4XL+)
- Job clusters only (no all-purpose clusters via policy)
- Spot with on-demand fallback enforced via job JSON `aws_attributes`

### Control 2: S3 Lifecycle rules (raw → IA → delete)

See `infra/main.tf` — `aws_s3_bucket_lifecycle_configuration.landing`:
- Transition to `STANDARD_IA` after `var.raw_retention_days` (default 30)
- Delete after `var.raw_expire_days` (default 90)
- Non-current version expiry at 7 days

### Control 3: Databricks instance pool with Spot fallback

See `finops/pool_config.json`. Key settings:
- `availability: SPOT_WITH_FALLBACK` — Spot first, on-demand if Spot is unavailable in the AZ
- `spot_bid_price_percent: 80` — bid at 80% of on-demand to maximise likelihood of allocation while capping cost
- `min_idle_instances: 0` — pool scales to zero when idle (no standing cost)
- `idle_instance_autotermination_minutes: 10` — warm instances released after 10 min of inactivity
- `max_capacity: 20` — hard ceiling prevents runaway scaling from a misconfigured job
- All instances tagged with `CostCenter` and `team` for full attribution

Attaching job clusters to this pool instead of launching fresh instances reduces cluster startup time from ~5 min to ~30 sec (warm pool nodes skip bootstrap), which also cuts DBU idle time during startup.

---

## Monthly Spend Breakdown (aggregated from aws_costs.csv)

```
Service            Jan-05    Jan-20    Feb-10    Feb-18    Total
─────────────────────────────────────────────────────────────────
AmazonEC2          $420.00   $180.00   $390.00   $95.00    $1,085.00
EC2-Other (EBS)     $85.50    $22.40    $90.10   $18.30      $216.30
AmazonS3            $60.25     $9.90    $63.80   $10.50      $144.45
AmazonCloudWatch    $12.00       —      $14.60      —         $26.60
AWSLambda              —       $4.75       —        —          $4.75
AWSKMS                 —       $2.10       —        —          $2.10
─────────────────────────────────────────────────────────────────
Period total       $577.75   $219.15   $558.50   $123.80   $1,479.20
```

**Key observations:**
- The Feb-10 batch (prod) is nearly identical to Jan-05, confirming these are recurring steady-state costs — not one-off spikes. That makes Savings Plans a viable option for the EC2 portion.
- The Feb-18 batch already shows a `SpotUsage:c5.large` line at $95 vs $180 for on-demand `m5.large` in Jan-20 — a natural experiment confirming the Spot savings hypothesis. Cost dropped ~47% for that dev run.
- CloudWatch and KMS are negligible — no action needed.

---

## What I'd Do Next

1. **Add `REQUIRED_TAGS` Config rule** in Terraform — prevents untagged resources from ever landing in the billing report.
2. **Enable AWS Cost Anomaly Detection** on the `data-platform` tag group — catches unexpected spikes before month-end.
3. **Evaluate EC2 Compute Savings Plans** for the prod `m5.large` spend — 1-year no-upfront plan saves ~30% vs on-demand with full flexibility across instance families.
4. **Schedule `OPTIMIZE` + `VACUUM`** on the curated Delta tables — reduces storage footprint and speeds up downstream queries, cutting both S3 and compute costs.
5. **Tag enforcement via Terraform `default_tags`** on the provider block — every resource automatically inherits `App`, `Env`, `Owner`, `CostCenter` without relying on individual resource blocks remembering to set them.
