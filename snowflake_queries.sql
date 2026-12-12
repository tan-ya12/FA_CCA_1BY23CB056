-- 1BY23CB056 | FA CCA (BCB701). Run block by block.
-- [SETUP]
CREATE WAREHOUSE IF NOT EXISTS fa_wh WAREHOUSE_SIZE='XSMALL' AUTO_SUSPEND=60 AUTO_RESUME=TRUE;
CREATE DATABASE IF NOT EXISTS fa_db;
CREATE SCHEMA IF NOT EXISTS fa_db.market;
USE WAREHOUSE fa_wh; USE SCHEMA fa_db.market;
CREATE STAGE IF NOT EXISTS raw_stage;
CREATE OR REPLACE TABLE all_prices (ticker STRING, trade_date DATE, open FLOAT, high FLOAT, low FLOAT, close FLOAT, volume NUMBER);
-- Now upload all_prices.csv to stage RAW_STAGE (Snowsight: Catalog > FA_DB > MARKET > Stages > RAW_STAGE > + Files)

-- [LOAD]  screenshot A1
COPY INTO all_prices FROM @raw_stage PATTERN='.*all_prices.*' FILE_FORMAT=(TYPE=CSV SKIP_HEADER=1);
-- [QUERIES]
SELECT ticker, COUNT(*) AS rows_loaded, MIN(trade_date) AS first_date, MAX(trade_date) AS last_date
FROM all_prices GROUP BY ticker ORDER BY ticker;

-- Cleaning: de-duplicate, align to NSE calendar, treat zero-volume stock rows as gaps, forward-fill
CREATE OR REPLACE TABLE prices_dedup AS
SELECT * FROM all_prices QUALIFY ROW_NUMBER() OVER (PARTITION BY ticker, trade_date ORDER BY volume DESC) = 1;
CREATE OR REPLACE TABLE calendar AS SELECT trade_date FROM prices_dedup WHERE ticker='NSEI';
CREATE OR REPLACE TABLE prices_clean AS
WITH grid AS (SELECT t.ticker, c.trade_date FROM calendar c CROSS JOIN (SELECT DISTINCT ticker FROM prices_dedup) t),
j AS (SELECT g.ticker, g.trade_date,
        CASE WHEN p.volume=0 AND g.ticker NOT IN ('NSEI','BTC_USD') THEN NULL ELSE p.close END AS raw_close
      FROM grid g LEFT JOIN prices_dedup p ON p.ticker=g.ticker AND p.trade_date=g.trade_date)
SELECT ticker, trade_date,
  COALESCE(raw_close, LAG(raw_close) IGNORE NULLS OVER (PARTITION BY ticker ORDER BY trade_date)) AS close,
  CASE WHEN raw_close IS NULL THEN 1 ELSE 0 END AS was_missing
FROM j;
CREATE OR REPLACE VIEW returns AS
SELECT ticker, trade_date, close, LN(close / LAG(close) OVER (PARTITION BY ticker ORDER BY trade_date)) AS log_ret FROM prices_clean;
CREATE OR REPLACE VIEW crypto_returns AS
SELECT trade_date, LN(close / LAG(close) OVER (ORDER BY trade_date)) AS log_ret FROM prices_dedup WHERE ticker='BTC_USD';

-- screenshot B1: cleaning report
SELECT r.ticker, r.raw_rows, d.dedup_rows, r.raw_rows-d.dedup_rows AS duplicates, c.gaps_filled, c.final_rows
FROM (SELECT ticker, COUNT(*) raw_rows FROM all_prices GROUP BY ticker) r
JOIN (SELECT ticker, COUNT(*) dedup_rows FROM prices_dedup GROUP BY ticker) d ON r.ticker=d.ticker
JOIN (SELECT ticker, SUM(was_missing) gaps_filled, COUNT(*) final_rows FROM prices_clean GROUP BY ticker) c ON r.ticker=c.ticker
ORDER BY r.ticker;

-- screenshot C0: descriptive statistics
SELECT ticker, ROUND(AVG(log_ret)*100,4) mean_pct, ROUND(MEDIAN(log_ret)*100,4) median_pct,
  ROUND(STDDEV(log_ret)*100,4) sd_pct, ROUND(SKEW(log_ret),3) skewness, ROUND(KURTOSIS(log_ret),3) excess_kurt
FROM returns WHERE log_ret IS NOT NULL GROUP BY ticker ORDER BY excess_kurt DESC;

-- screenshot D0: correlation matrix
SELECT a.ticker, b.ticker AS ticker_2, ROUND(CORR(a.log_ret,b.log_ret),3) AS corr
FROM returns a JOIN returns b ON a.trade_date=b.trade_date
WHERE a.ticker NOT IN ('NSEI','BTC_USD') AND b.ticker NOT IN ('NSEI','BTC_USD') AND a.log_ret IS NOT NULL
GROUP BY a.ticker, b.ticker ORDER BY 1,2;

-- screenshot E1: 99% VaR on Rs 10,00,000, h = 7 days, Expected Shortfall
WITH s AS (SELECT ticker, AVG(log_ret) m, STDDEV(log_ret) sd,
             -PERCENTILE_CONT(0.01) WITHIN GROUP (ORDER BY log_ret) hs
           FROM returns WHERE log_ret IS NOT NULL GROUP BY ticker),
es AS (SELECT r.ticker, -AVG(r.log_ret) es FROM returns r JOIN s ON r.ticker=s.ticker WHERE r.log_ret <= -s.hs GROUP BY r.ticker)
SELECT s.ticker, ROUND(hs*1000000,0) hs_1d, ROUND(hs*1000000*SQRT(7),0) hs_7d,
  ROUND((2.3263479*sd-m)*1000000,0) par_1d, ROUND((2.3263479*sd-m)*1000000*SQRT(7),0) par_7d,
  ROUND(es.es*1000000,0) es_1d
FROM s JOIN es ON s.ticker=es.ticker ORDER BY CASE WHEN s.ticker='BOSCHLTD' THEN 0 ELSE 1 END, s.ticker;

-- screenshot E2: credit scenario
SELECT 'Base' AS scenario, 0.02 pd, 0.45 lgd, 700000 ead, ROUND(0.02*0.45*700000,0) expected_loss
UNION ALL SELECT 'Stress PDx3', 0.06, 0.45, 700000, ROUND(0.06*0.45*700000,0);

-- screenshot F0: annualised return, volatility, Sharpe, beta (248 trading days, Rf 6.6%)
SELECT s.ticker, ROUND(AVG(s.log_ret)*248*100,2) ann_ret_pct, ROUND(STDDEV(s.log_ret)*SQRT(248)*100,2) ann_vol_pct,
  ROUND((AVG(s.log_ret)*248-0.066)/(STDDEV(s.log_ret)*SQRT(248)),3) sharpe,
  ROUND(REGR_SLOPE(s.log_ret,m.log_ret),3) beta, ROUND(POWER(CORR(s.log_ret,m.log_ret),2),3) r_squared
FROM returns s JOIN returns m ON s.trade_date=m.trade_date AND m.ticker='NSEI'
WHERE s.log_ret IS NOT NULL AND s.ticker<>'BTC_USD' GROUP BY s.ticker ORDER BY ann_ret_pct DESC;

-- screenshot F0b: annualised covariance matrix
SELECT a.ticker, b.ticker AS ticker_2, ROUND(COVAR_SAMP(a.log_ret,b.log_ret)*248,5) AS cov_ann
FROM returns a JOIN returns b ON a.trade_date=b.trade_date
WHERE a.ticker NOT IN ('NSEI','BTC_USD') AND b.ticker NOT IN ('NSEI','BTC_USD') AND a.log_ret IS NOT NULL
GROUP BY a.ticker, b.ticker ORDER BY 1,2;

-- screenshot F3: 30-day rolling volatility summary
WITH r AS (SELECT ticker, trade_date,
  STDDEV(log_ret) OVER (PARTITION BY ticker ORDER BY trade_date ROWS BETWEEN 29 PRECEDING AND CURRENT ROW)*SQRT(248)*100 v,
  COUNT(log_ret) OVER (PARTITION BY ticker ORDER BY trade_date ROWS BETWEEN 29 PRECEDING AND CURRENT ROW) n
  FROM returns WHERE ticker IN ('ADANIENT','BOSCHLTD','NSEI'))
SELECT ticker, ROUND(MIN(v),1) min_vol, ROUND(MEDIAN(v),1) median_vol, ROUND(MAX(v),1) max_vol FROM r WHERE n=30 GROUP BY ticker ORDER BY ticker;

-- screenshot G0a: 3-sigma outlier counts
WITH st AS (SELECT ticker, AVG(log_ret) m, STDDEV(log_ret) s FROM returns GROUP BY ticker)
SELECT r.ticker, COUNT(*) outlier_days, SUM(CASE WHEN r.log_ret<0 THEN 1 ELSE 0 END) down_days,
  SUM(CASE WHEN r.log_ret>0 THEN 1 ELSE 0 END) up_days
FROM returns r JOIN st ON r.ticker=st.ticker
WHERE ABS(r.log_ret-st.m)>3*st.s AND r.ticker<>'BTC_USD' GROUP BY r.ticker ORDER BY outlier_days DESC;

-- screenshot G0b: the individual outlier days with NIFTY's move
WITH st AS (SELECT ticker, AVG(log_ret) m, STDDEV(log_ret) s FROM returns GROUP BY ticker)
SELECT r.ticker, r.trade_date, ROUND(r.log_ret*100,2) ret_pct, ROUND((r.log_ret-st.m)/st.s,1) z, ROUND(n.log_ret*100,2) nifty_pct
FROM returns r JOIN st ON r.ticker=st.ticker JOIN returns n ON n.trade_date=r.trade_date AND n.ticker='NSEI'
WHERE ABS(r.log_ret-st.m)>3*st.s AND r.ticker IN ('BOSCHLTD','ADANIENT') ORDER BY r.ticker, r.trade_date;

-- screenshot G1a: crypto (own 7-day calendar, x365) against stocks (x248)
SELECT 'BTC_USD' AS instrument, COUNT(log_ret) obs, ROUND(STDDEV(log_ret)*100,3) daily_vol,
  ROUND(STDDEV(log_ret)*SQRT(365)*100,2) annual_vol, ROUND(SKEW(log_ret),3) skewness, ROUND(KURTOSIS(log_ret),3) excess_kurt
FROM crypto_returns WHERE log_ret IS NOT NULL
UNION ALL
SELECT ticker, COUNT(log_ret), ROUND(STDDEV(log_ret)*100,3), ROUND(STDDEV(log_ret)*SQRT(248)*100,2),
  ROUND(SKEW(log_ret),3), ROUND(KURTOSIS(log_ret),3)
FROM returns WHERE log_ret IS NOT NULL AND ticker<>'BTC_USD' GROUP BY ticker ORDER BY annual_vol DESC;
