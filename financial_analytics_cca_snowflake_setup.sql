-- =====================================================================
-- Financial Analytics (BCB701) CCA - Snowflake worksheet
-- Paste into a Snowsight worksheet. Select a whole section and use Run All
-- (the triangle button runs only the statement under your cursor).
-- Screenshot each result for the matching figure in the report.
-- =====================================================================

-- ---------------- SECTION 0: YOUR PARAMETERS (edit these) ----------------
-- Ticker names must match the ALL_PRICES table (M&M -> MM, BAJAJ-AUTO -> BAJAJ_AUTO)
SET s1 = 'BHARTIARTL';  SET s2 = 'ONGC';  SET s3 = 'BAJAJ_AUTO';  SET s4 = 'TATACONSUM';  SET s5 = 'GAIL';
SET crypto_tk = 'BTC_USD';
SET var_stock = 'BHARTIARTL';  -- TEMPORARY: replace with the top max-Sharpe stock from Colab Cell 10
SET p_tail    = 0.01;          -- R = 8 is even, so 99% confidence
SET z         = 2.326;         -- z for 99%
SET h         = 7;             -- your VaR horizon in days
SET rv_stock  = 'ONGC';        -- stock for rolling volatility
SET candle_stock = 'ONGC';
SET m_start = '2024-06-01';  SET m_end = '2024-06-30';

-- ---------------- SECTION 1: setup (Part A) -> Fig A.2 ----------------
CREATE WAREHOUSE IF NOT EXISTS fa_wh
  WAREHOUSE_SIZE='XSMALL' AUTO_SUSPEND=60 AUTO_RESUME=TRUE;
CREATE DATABASE IF NOT EXISTS fa_db;
CREATE SCHEMA IF NOT EXISTS fa_db.market;
USE WAREHOUSE fa_wh; USE DATABASE fa_db; USE SCHEMA market;

-- (now run Colab cells 1-4 to load ALL_PRICES)

-- ---------------- SECTION 2: verify load (Part A) -> Table A.1, Fig A.5 ----------------
SELECT ticker, COUNT(*) AS rows_loaded, MIN(trade_date) AS first_date, MAX(trade_date) AS last_date
FROM fa_db.market.all_prices GROUP BY ticker ORDER BY ticker;

-- ---------------- SECTION 3: cleaning (Part B) -> Figs B.1-B.4, Table B.1 ----------------
-- 3a. nulls
SELECT ticker, COUNT(*) AS total_rows,
       COUNT(*) - COUNT(close)  AS null_close,
       COUNT(*) - COUNT(open)   AS null_open,
       COUNT(*) - COUNT(volume) AS null_volume
FROM fa_db.market.all_prices GROUP BY ticker;

-- 3b. duplicates
SELECT ticker, trade_date, COUNT(*) AS n
FROM fa_db.market.all_prices GROUP BY ticker, trade_date HAVING COUNT(*) > 1;

SELECT ticker, COUNT(*) - COUNT(DISTINCT trade_date) AS duplicates
FROM fa_db.market.all_prices GROUP BY ticker;

-- 3c. clean, aligned, forward-filled table
CREATE OR REPLACE TABLE fa_db.market.clean_prices AS
WITH dedup AS (
  SELECT * FROM fa_db.market.all_prices
  QUALIFY ROW_NUMBER() OVER (PARTITION BY ticker, trade_date ORDER BY trade_date) = 1
),
cal  AS (SELECT DISTINCT trade_date FROM dedup WHERE ticker = 'NSEI'),
tk   AS (SELECT DISTINCT ticker FROM dedup),
grid AS (SELECT tk.ticker, cal.trade_date FROM tk CROSS JOIN cal)
SELECT g.ticker, g.trade_date,
       d.close AS close_raw,
       LAST_VALUE(d.close) IGNORE NULLS OVER (
         PARTITION BY g.ticker ORDER BY g.trade_date
         ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS close,
       IFF(d.close IS NULL, 1, 0) AS was_filled
FROM grid g
LEFT JOIN dedup d ON d.ticker = g.ticker AND d.trade_date = g.trade_date;

-- 3d. cleaning summary (Table B.1)
SELECT c.ticker,
       a.rows_before,
       a.rows_before - a.distinct_dates AS duplicates_removed,
       SUM(c.was_filled) AS gaps_filled,
       COUNT(*) AS rows_after
FROM fa_db.market.clean_prices c
JOIN (SELECT ticker, COUNT(*) rows_before, COUNT(DISTINCT trade_date) distinct_dates
      FROM fa_db.market.all_prices GROUP BY ticker) a ON a.ticker = c.ticker
GROUP BY c.ticker, a.rows_before, a.distinct_dates ORDER BY c.ticker;
-- note: for the crypto, "rows_after" is lower because weekends are dropped when aligning to NSE dates

-- 3e. log returns view
CREATE OR REPLACE VIEW fa_db.market.returns AS
SELECT ticker, trade_date, close,
       LN(close / LAG(close) OVER (PARTITION BY ticker ORDER BY trade_date)) AS log_ret
FROM fa_db.market.clean_prices;

SELECT * FROM fa_db.market.returns ORDER BY ticker, trade_date LIMIT 10;
SELECT ticker, COUNT(log_ret) AS valid_returns FROM fa_db.market.returns GROUP BY ticker;

-- ---------------- SECTION 4: descriptive stats (Part C) -> Table C.1, Fig C.1 ----------------
SELECT ticker,
       ROUND(AVG(log_ret)*100, 4)              AS mean_pct,
       ROUND(MEDIAN(log_ret)*100, 4)           AS median_pct,
       ROUND(STDDEV(log_ret)*100, 4)           AS vol_daily_pct,
       ROUND(STDDEV(log_ret)*SQRT(252)*100, 2) AS vol_annual_pct,
       ROUND(SKEW(log_ret), 3)                 AS skewness,
       ROUND(KURTOSIS(log_ret), 3)             AS excess_kurtosis,
       ROUND(MIN(log_ret)*100, 2)              AS worst_day_pct,
       ROUND(MAX(log_ret)*100, 2)              AS best_day_pct
FROM fa_db.market.returns
WHERE log_ret IS NOT NULL AND ticker IN ($s1,$s2,$s3,$s4,$s5)
GROUP BY ticker ORDER BY vol_daily_pct DESC;

-- ---------------- SECTION 5: correlation (Part D) -> Table D.1, Fig D.1 ----------------
CREATE OR REPLACE VIEW fa_db.market.v_corr AS
SELECT a.ticker AS stock_1, b.ticker AS stock_2,
       ROUND(CORR(a.log_ret, b.log_ret), 3) AS correlation
FROM fa_db.market.returns a
JOIN fa_db.market.returns b ON a.trade_date = b.trade_date
WHERE a.ticker NOT IN ('NSEI') AND b.ticker NOT IN ('NSEI')
  AND a.log_ret IS NOT NULL AND b.log_ret IS NOT NULL
GROUP BY a.ticker, b.ticker;

SELECT * FROM fa_db.market.v_corr
WHERE stock_1 IN ($s1,$s2,$s3,$s4,$s5) AND stock_2 IN ($s1,$s2,$s3,$s4,$s5)
ORDER BY stock_1, stock_2;

-- most / least correlated pair
SELECT * FROM fa_db.market.v_corr
WHERE stock_1 < stock_2 AND stock_1 IN ($s1,$s2,$s3,$s4,$s5) AND stock_2 IN ($s1,$s2,$s3,$s4,$s5)
ORDER BY correlation DESC;

-- base-100 and cumulative performance (Table D.2)
CREATE OR REPLACE VIEW fa_db.market.v_norm100 AS
SELECT ticker, trade_date,
       100 * close / FIRST_VALUE(close) OVER (PARTITION BY ticker ORDER BY trade_date) AS idx100
FROM fa_db.market.clean_prices;

SELECT ticker,
       MIN_BY(close, trade_date) AS start_price,
       MAX_BY(close, trade_date) AS end_price,
       ROUND(100 * MAX_BY(close, trade_date) / MIN_BY(close, trade_date), 1) AS ending_index,
       ROUND(100 * (MAX_BY(close, trade_date) / MIN_BY(close, trade_date) - 1), 1) AS total_return_pct
FROM fa_db.market.clean_prices
WHERE ticker IN ($s1,$s2,$s3,$s4,$s5,'NSEI') GROUP BY ticker;

-- candlestick data for one month
SELECT trade_date, open, high, low, close, volume
FROM fa_db.market.all_prices
WHERE ticker = $candle_stock AND trade_date BETWEEN $m_start AND $m_end
ORDER BY trade_date;

-- ---------------- SECTION 6: VaR (Part E) -> Table E.1, Figs E.1, E.3 ----------------
-- Historical simulation
SELECT ticker,
       ROUND(-PERCENTILE_CONT($p_tail) WITHIN GROUP (ORDER BY log_ret) * 100, 3)                AS hs_var_1d_pct,
       ROUND(-PERCENTILE_CONT($p_tail) WITHIN GROUP (ORDER BY log_ret) * 1000000, 0)            AS hs_var_1d_inr,
       ROUND(-PERCENTILE_CONT($p_tail) WITHIN GROUP (ORDER BY log_ret) * 1000000 * SQRT($h), 0) AS hs_var_hday_inr
FROM fa_db.market.returns
WHERE ticker = $var_stock AND log_ret IS NOT NULL GROUP BY ticker;

-- Parametric (normal)
SELECT ticker,
       AVG(log_ret) AS mu, STDDEV(log_ret) AS sigma,
       ROUND(-(AVG(log_ret) - $z * STDDEV(log_ret)) * 100, 3)                AS param_var_1d_pct,
       ROUND(-(AVG(log_ret) - $z * STDDEV(log_ret)) * 1000000, 0)            AS param_var_1d_inr,
       ROUND(-(AVG(log_ret) - $z * STDDEV(log_ret)) * 1000000 * SQRT($h), 0) AS param_var_hday_inr
FROM fa_db.market.returns
WHERE ticker = $var_stock AND log_ret IS NOT NULL GROUP BY ticker;

-- Credit EL: edit PD, LGD, EAD to your values (Table E.2)
SELECT 0.04 AS pd, 0.45 AS lgd, 700000 AS ead,
       0.04*0.45*700000 AS el_base,
       LEAST(0.04*3,1)*0.45*700000 AS el_stressed;

-- ---------------- SECTION 7: portfolio inputs + beta (Part F) -> Tables F.1, F.2, F.4 ----------------
SELECT ticker,
       ROUND(AVG(log_ret)*252*100, 2)          AS ann_return_pct,
       ROUND(STDDEV(log_ret)*SQRT(252)*100, 2) AS ann_vol_pct
FROM fa_db.market.returns
WHERE log_ret IS NOT NULL AND ticker IN ($s1,$s2,$s3,$s4,$s5) GROUP BY ticker;

SELECT a.ticker AS stock_1, b.ticker AS stock_2,
       ROUND(COVAR_SAMP(a.log_ret, b.log_ret) * 252, 6) AS ann_cov
FROM fa_db.market.returns a
JOIN fa_db.market.returns b ON a.trade_date = b.trade_date
WHERE a.ticker IN ($s1,$s2,$s3,$s4,$s5) AND b.ticker IN ($s1,$s2,$s3,$s4,$s5)
GROUP BY a.ticker, b.ticker ORDER BY stock_1, stock_2;

CREATE OR REPLACE VIEW fa_db.market.v_beta AS
SELECT s.ticker,
       ROUND(REGR_SLOPE(s.log_ret, m.log_ret), 3) AS beta,
       ROUND(CORR(s.log_ret, m.log_ret), 3)       AS corr_with_nifty
FROM fa_db.market.returns s
JOIN fa_db.market.returns m ON s.trade_date = m.trade_date AND m.ticker = 'NSEI'
WHERE s.ticker <> 'NSEI'
GROUP BY s.ticker;

SELECT * FROM fa_db.market.v_beta WHERE ticker IN ($s1,$s2,$s3,$s4,$s5) ORDER BY beta DESC;

-- ---------------- SECTION 8: rolling volatility (Part F) ----------------
SELECT trade_date,
       ROUND(STDDEV(log_ret) OVER (ORDER BY trade_date
             ROWS BETWEEN 29 PRECEDING AND CURRENT ROW) * SQRT(252) * 100, 2) AS roll_vol_30_ann_pct
FROM fa_db.market.returns
WHERE ticker = $rv_stock AND log_ret IS NOT NULL
ORDER BY trade_date;

-- min / max of rolling vol and when it peaked
WITH rv AS (
  SELECT trade_date,
         STDDEV(log_ret) OVER (ORDER BY trade_date ROWS BETWEEN 29 PRECEDING AND CURRENT ROW) * SQRT(252) * 100 AS v,
         ROW_NUMBER() OVER (ORDER BY trade_date) AS rn
  FROM fa_db.market.returns WHERE ticker = $rv_stock AND log_ret IS NOT NULL)
SELECT ROUND(MIN(v),2) AS min_vol, ROUND(MAX(v),2) AS max_vol, MAX_BY(trade_date, v) AS peak_date
FROM rv WHERE rn >= 30;

-- ---------------- SECTION 9: anomalies (Part G) -> Tables G.1, G.2, Fig G.1 ----------------
WITH st AS (
  SELECT ticker, AVG(log_ret) AS m, STDDEV(log_ret) AS s
  FROM fa_db.market.returns WHERE log_ret IS NOT NULL GROUP BY ticker)
SELECT r.ticker, r.trade_date,
       ROUND(r.log_ret*100, 2)           AS return_pct,
       ROUND((r.log_ret - x.m) / x.s, 2) AS z_score
FROM fa_db.market.returns r JOIN st x ON r.ticker = x.ticker
WHERE ABS(r.log_ret - x.m) > 3 * x.s AND r.ticker IN ($s1,$s2,$s3,$s4,$s5)
ORDER BY r.ticker, r.trade_date;

WITH st AS (
  SELECT ticker, AVG(log_ret) AS m, STDDEV(log_ret) AS s, COUNT(log_ret) AS n
  FROM fa_db.market.returns WHERE log_ret IS NOT NULL GROUP BY ticker)
SELECT r.ticker,
       COUNT(*) AS outlier_days,
       COUNT_IF(r.log_ret > x.m) AS up_days,
       COUNT_IF(r.log_ret < x.m) AS down_days,
       ROUND(MAX(x.n) * 0.0027, 1) AS expected_under_normal
FROM fa_db.market.returns r JOIN st x ON r.ticker = x.ticker
WHERE ABS(r.log_ret - x.m) > 3 * x.s AND r.ticker IN ($s1,$s2,$s3,$s4,$s5)
GROUP BY r.ticker ORDER BY outlier_days DESC;

-- ---------------- SECTION 10: crypto (Part G) -> Table G.3, Fig G.3 ----------------
WITH c AS (
  SELECT trade_date, LN(close / LAG(close) OVER (ORDER BY trade_date)) AS log_ret
  FROM fa_db.market.all_prices WHERE ticker = $crypto_tk)
SELECT COUNT(log_ret)                          AS n_days,
       ROUND(STDDEV(log_ret)*100, 3)           AS vol_daily_pct,
       ROUND(STDDEV(log_ret)*SQRT(365)*100, 2) AS vol_annual_pct,
       ROUND(SKEW(log_ret), 3)                 AS skewness,
       ROUND(KURTOSIS(log_ret), 3)             AS excess_kurtosis,
       ROUND(MIN(log_ret)*100, 2)              AS worst_day_pct,
       ROUND(MAX(log_ret)*100, 2)              AS best_day_pct
FROM c WHERE log_ret IS NOT NULL;

-- NIFTY row for Table G.3
SELECT ROUND(STDDEV(log_ret)*100,3) vol_daily_pct, ROUND(STDDEV(log_ret)*SQRT(252)*100,2) vol_annual_pct,
       ROUND(SKEW(log_ret),3) skewness, ROUND(KURTOSIS(log_ret),3) excess_kurtosis,
       ROUND(MIN(log_ret)*100,2) worst_day_pct, ROUND(MAX(log_ret)*100,2) best_day_pct
FROM fa_db.market.returns WHERE ticker = 'NSEI' AND log_ret IS NOT NULL;
