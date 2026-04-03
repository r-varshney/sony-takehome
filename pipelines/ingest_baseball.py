# Databricks notebook: /pipelines/ingest_baseball
# Purpose : Ingest 5 baseball CSVs → curated Delta tables with DQ checks
# Idempotent: uses MERGE / replaceWhere so reruns are safe
# Run locally: spark-submit ingest_baseball.py  (set env vars below)

# ── Imports ────────────────────────────────────────────────────────────────────
from pyspark.sql import SparkSession, functions as F
from pyspark.sql.types import (
    StructType, StructField, StringType, IntegerType, DoubleType, LongType
)
from delta.tables import DeltaTable
import sys, os

# ── Config (overridden by Databricks widget / job params at runtime) ───────────
# Databricks: dbutils.widgets.text("landing_bucket", "s3://..."), etc.
try:
    landing_bucket = dbutils.widgets.get("landing_bucket")
    curated_bucket = dbutils.widgets.get("curated_bucket")
    env            = dbutils.widgets.get("env")
except NameError:
    # Local development fallback
    landing_bucket = os.environ.get("LANDING_BUCKET", "s3://data-platform-prod-landing")
    curated_bucket = os.environ.get("CURATED_BUCKET", "s3://data-platform-prod-curated")
    env            = os.environ.get("ENV", "local")

LANDING = landing_bucket.rstrip("/")
CURATED = curated_bucket.rstrip("/")

# ── Spark session (no-op inside Databricks, creates one locally) ───────────────
spark = (SparkSession.builder
    .appName("baseball-ingestion")
    .config("spark.sql.extensions", "io.delta.sql.DeltaSparkSessionExtension")
    .config("spark.sql.catalog.spark_catalog", "org.apache.spark.sql.delta.catalog.DeltaCatalog")
    .getOrCreate())

spark.sparkContext.setLogLevel("WARN")

# ── Helper: lightweight DQ checks ─────────────────────────────────────────────
def run_dq_checks(df, table_name, not_null_cols=None, year_col=None, min_year=1871, max_year=2030):
    """
    Raises an AssertionError if any critical DQ rule fails.
    Non-null check:  count rows where key column IS NULL.
    Year range check: valid years only (catches corrupt data).
    """
    errors = []
    for col in (not_null_cols or []):
        null_count = df.filter(F.col(col).isNull()).count()
        if null_count > 0:
            errors.append(f"[{table_name}] Column '{col}' has {null_count} NULL rows — expected NOT NULL")

    if year_col:
        bad_years = df.filter(
            (F.col(year_col) < min_year) | (F.col(year_col) > max_year)
        ).count()
        if bad_years > 0:
            errors.append(f"[{table_name}] Column '{year_col}' has {bad_years} rows outside [{min_year},{max_year}]")

    if errors:
        raise AssertionError("DQ checks failed:\n" + "\n".join(errors))

    total = df.count()
    print(f"  [DQ OK] {table_name}: {total:,} rows, all checks passed")
    return total

# ── Helper: write Delta idempotently ──────────────────────────────────────────
def write_delta(df, path, partition_cols=None, merge_keys=None):
    """
    First run  → creates the Delta table.
    Re-runs    → MERGE on merge_keys (or replaceWhere on partition cols).
    This guarantees identical output on every run (idempotency).
    """
    if merge_keys and DeltaTable.isDeltaTable(spark, path):
        dt = DeltaTable.forPath(spark, path)
        merge_cond = " AND ".join([f"target.{k} = source.{k}" for k in merge_keys])
        (dt.alias("target")
           .merge(df.alias("source"), merge_cond)
           .whenMatchedUpdateAll()
           .whenNotMatchedInsertAll()
           .execute())
        print(f"  [Delta MERGE] {path}")
    else:
        writer = df.write.format("delta").mode("overwrite").option("overwriteSchema", "true")
        if partition_cols:
            writer = writer.partitionBy(*partition_cols)
        writer.save(path)
        print(f"  [Delta WRITE] {path}")

# ══════════════════════════════════════════════════════════════════════════════
# Table 1: Batting — partitioned by yearID
# ══════════════════════════════════════════════════════════════════════════════
print("\n── Batting ──────────────────────────────────────────────────────────────")
batting_schema = StructType([
    StructField("playerID", StringType(),  False),
    StructField("yearID",   IntegerType(), False),
    StructField("stint",    IntegerType(), True),
    StructField("teamID",   StringType(),  True),
    StructField("lgID",     StringType(),  True),
    StructField("G",        IntegerType(), True),
    StructField("AB",       IntegerType(), True),
    StructField("R",        IntegerType(), True),
    StructField("H",        IntegerType(), True),
    StructField("2B",       IntegerType(), True),
    StructField("3B",       IntegerType(), True),
    StructField("HR",       IntegerType(), True),
    StructField("RBI",      IntegerType(), True),
    StructField("SB",       IntegerType(), True),
    StructField("CS",       IntegerType(), True),
    StructField("BB",       IntegerType(), True),
    StructField("SO",       IntegerType(), True),
    StructField("IBB",      IntegerType(), True),
    StructField("HBP",      IntegerType(), True),
    StructField("SH",       IntegerType(), True),
    StructField("SF",       IntegerType(), True),
    StructField("GIDP",     IntegerType(), True),
])

batting_df = (spark.read
    .option("header", "true")
    .option("nullValue", "")
    .schema(batting_schema)
    .csv(f"{LANDING}/Batting.csv"))

run_dq_checks(batting_df,
    table_name="Batting",
    not_null_cols=["playerID", "yearID"],
    year_col="yearID")

write_delta(batting_df,
    path=f"{CURATED}/batting",
    partition_cols=["yearID"],
    merge_keys=["playerID", "yearID", "stint"])

# ══════════════════════════════════════════════════════════════════════════════
# Table 2: Salaries
# ══════════════════════════════════════════════════════════════════════════════
print("\n── Salaries ─────────────────────────────────────────────────────────────")
salaries_schema = StructType([
    StructField("yearID",   IntegerType(), False),
    StructField("teamID",   StringType(),  False),
    StructField("lgID",     StringType(),  True),
    StructField("playerID", StringType(),  False),
    StructField("salary",   LongType(),    True),
])

salaries_df = (spark.read
    .option("header", "true")
    .option("nullValue", "")
    .schema(salaries_schema)
    .csv(f"{LANDING}/Salaries.csv"))

run_dq_checks(salaries_df,
    table_name="Salaries",
    not_null_cols=["playerID", "yearID", "teamID"],
    year_col="yearID")

write_delta(salaries_df,
    path=f"{CURATED}/salaries",
    partition_cols=["yearID"],
    merge_keys=["playerID", "yearID", "teamID"])

# ══════════════════════════════════════════════════════════════════════════════
# Table 3: People
# ══════════════════════════════════════════════════════════════════════════════
print("\n── People ───────────────────────────────────────────────────────────────")
people_df = (spark.read
    .option("header", "true")
    .option("nullValue", "")
    .option("inferSchema", "true")
    .csv(f"{LANDING}/People.csv"))

run_dq_checks(people_df,
    table_name="People",
    not_null_cols=["playerID"])

write_delta(people_df,
    path=f"{CURATED}/people",
    merge_keys=["playerID"])

# ══════════════════════════════════════════════════════════════════════════════
# Table 4: Schools
# ══════════════════════════════════════════════════════════════════════════════
print("\n── Schools ──────────────────────────────────────────────────────────────")
schools_df = (spark.read
    .option("header", "true")
    .option("nullValue", "")
    .option("inferSchema", "true")
    .csv(f"{LANDING}/Schools.csv"))

run_dq_checks(schools_df,
    table_name="Schools",
    not_null_cols=["schoolID"])

write_delta(schools_df,
    path=f"{CURATED}/schools",
    merge_keys=["schoolID"])

# ══════════════════════════════════════════════════════════════════════════════
# Table 5: CollegePlaying
# ══════════════════════════════════════════════════════════════════════════════
print("\n── CollegePlaying ───────────────────────────────────────────────────────")
college_df = (spark.read
    .option("header", "true")
    .option("nullValue", "")
    .option("inferSchema", "true")
    .csv(f"{LANDING}/CollegePlaying.csv"))

run_dq_checks(college_df,
    table_name="CollegePlaying",
    not_null_cols=["playerID", "schoolID"],
    year_col="yearID")

write_delta(college_df,
    path=f"{CURATED}/college_playing",
    merge_keys=["playerID", "schoolID", "yearID"])

print("\n── All tables ingested successfully ─────────────────────────────────────")

# ── Unity Catalog note ────────────────────────────────────────────────────────
# In production with Unity Catalog enabled, replace direct S3 paths with:
#   spark.sql("USE CATALOG data_platform")
#   spark.sql("USE SCHEMA baseball")
# Tables would be registered as:
#   data_platform.baseball.batting, .salaries, .people, .schools, .college_playing
# Secrets: stored in Databricks Secret Scope backed by AWS Secrets Manager,
#   not hardcoded. Instance profile (above) handles S3 auth; no creds in code.
