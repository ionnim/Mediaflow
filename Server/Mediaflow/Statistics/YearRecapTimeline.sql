SELECT month,sum(active_ms) activeMs,count(*) FILTER(WHERE active_ms>0) activeDays,
       sum(unknown_ms) unknownMs,sum(covered_ms) coveredMs
FROM mf_year_days GROUP BY month ORDER BY month
