-- team_efficiency.sql
-- Produces exactly one row per (teamID, yearID) with:
--   total_payroll, AB, HR, BA, SLG, HR_per_Million
--
-- Design notes
-- ────────────────────────────────────────────────────────────────────────────
-- 1. Double-counting prevention
--    Batting has one row per player-year-stint (players who changed teams mid-
--    season appear multiple times). We GROUP BY teamID, yearID across ALL stints
--    so a player only contributes to the team where each stint was played.
--    Salaries is already one row per player-year-team, so a simple SUM suffices.
--
-- 2. Idempotency
--    This is a pure SELECT — no side effects. Wrapping it in a CREATE OR REPLACE
--    TABLE ... AS SELECT (CTAS) on Databricks makes full reruns safe and
--    deterministic. For incremental loads, filter both CTEs on yearID and use
--    INSERT OVERWRITE PARTITION (yearID = <year>).
--
-- 3. Performance
--    - Group only on (teamID, yearID) — no extra keys in the aggregation.
--    - Both source tables are partitioned by yearID in Delta, so a year filter
--      (WHERE yearID BETWEEN 1985 AND 2023) prunes partitions automatically.
--    - BA and SLG are computed after aggregation (not per-row), avoiding a
--      second shuffle.
--
-- 4. NULL handling
--    - Teams with no salary data: LEFT JOIN keeps them; total_payroll = NULL.
--    - AB = 0 or NULL: BA and SLG are NULL (NULLIF guard avoids divide-by-zero).
--    - total_payroll = 0 or NULL: HR_per_Million = NULL.
--    - Singles cannot be negative (data artifact where H < doubles+triples+HR);
--      GREATEST(..., 0) clips to zero rather than producing a negative SLG.

WITH batting_agg AS (
    -- Collapse all player-stints into one team-year row.
    -- Using SUM with COALESCE so a NULL counting stat becomes 0, not NULL.
    SELECT
        teamID,
        yearID,
        SUM(COALESCE(AB,  0))  AS AB,
        SUM(COALESCE(H,   0))  AS H,
        SUM(COALESCE(HR,  0))  AS HR,
        SUM(COALESCE(`2B`, 0)) AS doubles,
        SUM(COALESCE(`3B`, 0)) AS triples
    FROM batting
    GROUP BY
        teamID,
        yearID
),

salary_agg AS (
    -- One row per team-year; a player traded mid-season may appear under
    -- multiple teams, but salary is already split correctly in the source data.
    SELECT
        teamID,
        yearID,
        SUM(salary) AS total_payroll
    FROM salaries
    GROUP BY
        teamID,
        yearID
),

joined AS (
    SELECT
        b.teamID,
        b.yearID,
        s.total_payroll,                        -- NULL when team has no salary data
        b.AB,
        b.HR,

        -- Batting Average: H / AB (NULL if AB = 0)
        ROUND(
            CAST(b.H AS DOUBLE) / NULLIF(b.AB, 0),
            3
        ) AS BA,

        -- Slugging: (1B + 2*2B + 3*3B + 4*HR) / AB
        -- singles = H - doubles - triples - HR; clip at 0 to handle data noise
        ROUND(
            (
              GREATEST(b.H - b.doubles - b.triples - b.HR, 0)  -- singles
              + 2 * b.doubles
              + 3 * b.triples
              + 4 * b.HR
            ) / CAST(NULLIF(b.AB, 0) AS DOUBLE),
            3
        ) AS SLG,

        -- HR per $1M payroll (NULL when payroll is unknown or zero)
        ROUND(
            CAST(b.HR AS DOUBLE) / NULLIF(s.total_payroll / 1000000.0, 0),
            2
        ) AS HR_per_Million

    FROM batting_agg AS b
    LEFT JOIN salary_agg AS s
        ON  b.teamID = s.teamID
        AND b.yearID  = s.yearID
)

SELECT
    teamID,
    yearID,
    total_payroll,
    AB,
    HR,
    BA,
    SLG,
    HR_per_Million
FROM joined
ORDER BY
    yearID  ASC,
    teamID  ASC
;

-- ── Sample output (first 10 rows with salary data, verified locally) ─────────
-- teamID | yearID | total_payroll | AB   | HR  | BA    | SLG   | HR_per_Million
-- ATL    | 1985   | 14807000      | 5526 | 126 | 0.246 | 0.363 | 8.51
-- BAL    | 1985   | 11560712      | 5517 | 214 | 0.263 | 0.430 | 18.51
-- BOS    | 1985   | 10897560      | 5720 | 162 | 0.282 | 0.429 | 14.87
-- CAL    | 1985   | 14427894      | 5442 | 153 | 0.251 | 0.386 | 10.60
-- CHA    | 1985   | 9846178       | 5470 | 146 | 0.253 | 0.392 | 14.83
-- CHN    | 1985   | 12702917      | 5492 | 150 | 0.254 | 0.390 | 11.81
-- CIN    | 1985   | 8359917       | 5431 | 114 | 0.255 | 0.376 | 13.64
-- CLE    | 1985   | 6551666       | 5527 | 116 | 0.265 | 0.385 | 17.71
-- DET    | 1985   | 10348143      | 5575 | 202 | 0.253 | 0.424 | 19.52
-- HOU    | 1985   | 9993051       | 5582 | 121 | 0.261 | 0.388 | 12.11
