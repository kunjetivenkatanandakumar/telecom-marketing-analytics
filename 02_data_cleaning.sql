
USE DATABASE MARKETING_DB;
CREATE SCHEMA IF NOT EXISTS CLEAN;

-- ---------------------------------------------------------------------
-- 1. Reference: city to standard region
--    The raw region column is spread across all cities (for example, Chennai
--    appears in Central, East, North, South and West). This mapping gives
--    each city a single region. It is based on conventional geography, so
--    confirm it with the business owner before using it for reporting.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE CLEAN.REF_CITY_REGION (
    city             VARCHAR PRIMARY KEY,
    region_from_city VARCHAR NOT NULL
);

INSERT INTO CLEAN.REF_CITY_REGION (city, region_from_city) VALUES
    ('Ahmedabad', 'West'),
    ('Bengaluru', 'South'),
    ('Chennai',   'South'),
    ('Delhi',     'North'),
    ('Hyderabad', 'South'),
    ('Kolkata',   'East'),
    ('Mumbai',    'West'),
    ('Pune',      'West');

-- ---------------------------------------------------------------------
-- 2. CUSTOMER_PROFILES
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE CLEAN.CUSTOMER_PROFILES AS
WITH typed AS (
    SELECT
        TRIM(customer_id)                                         AS customer_id,
        TRIM(age_band)                                            AS age_band,
        TRIM(city)                                                AS city,
        TRIM(region)                                              AS region_raw,
        TRIM(customer_segment)                                    AS customer_segment,
        TRIM(subscription_type)                                   AS subscription_type,
        TRIM(current_plan)                                        AS current_plan,
        TRY_TO_DATE(TRIM(signup_date), 'YYYY-MM-DD')              AS signup_date,
        TRY_TO_NUMBER(TRIM(tenure_months), 10, 1)                 AS tenure_months,
        TRY_TO_NUMBER(TRIM(monthly_spend_inr), 12, 2)             AS monthly_spend_inr,
        TRY_TO_NUMBER(TRIM(avg_data_usage_gb), 10, 2)             AS avg_data_usage_gb,
        TRY_TO_NUMBER(TRIM(avg_voice_minutes), 10, 0)             AS avg_voice_minutes,
        TRY_TO_NUMBER(TRIM(monthly_sms_count), 10, 0)             AS monthly_sms_count,
        TRIM(device_type)                                         AS device_type,
        TRIM(preferred_channel)                                   AS preferred_channel,
        TRY_TO_BOOLEAN(TRIM(app_user))                            AS app_user,
        TRY_TO_BOOLEAN(TRIM(autopay_enabled))                     AS autopay_enabled,
        TRY_TO_NUMBER(TRIM(support_calls_90d), 10, 0)             AS support_calls_90d,
        TRY_TO_NUMBER(TRIM(complaints_90d), 10, 0)                AS complaints_90d,
        TRY_TO_NUMBER(TRIM(network_satisfaction_score), 10, 0)    AS network_sat_raw,
        TRY_TO_NUMBER(TRIM(churn_risk_score), 10, 4)              AS churn_raw,
        TRY_TO_NUMBER(TRIM(customer_lifetime_value_inr), 14, 2)   AS clv_raw,
        COUNT(*) OVER (PARTITION BY TRIM(customer_id))            AS source_row_count
    FROM RAW.TELECOM_CUSTOMER_PROFILES
),
deduped AS (
    -- No duplicate customer_ids in the current files. This guard keeps the
    -- table at one row per customer if a future load contains duplicates.
    SELECT *
    FROM typed
    QUALIFY ROW_NUMBER() OVER (PARTITION BY customer_id ORDER BY signup_date DESC NULLS LAST) = 1
)
SELECT
    d.customer_id,
    d.age_band,
    d.city,
    r.region_from_city,                       -- analysis region (one per city)
    d.region_raw,                             -- original value, kept for audit trail
    d.customer_segment,
    d.subscription_type,
    d.current_plan,
    d.signup_date,
    d.tenure_months,
    d.monthly_spend_inr,
    d.avg_data_usage_gb,
    d.avg_voice_minutes,
    d.monthly_sms_count,
    d.device_type,
    d.preferred_channel,
    d.app_user,
    d.autopay_enabled,
    d.support_calls_90d,
    d.complaints_90d,
    IFF(d.network_sat_raw BETWEEN 1 AND 5, d.network_sat_raw, NULL)      AS network_satisfaction_score,
    IFF(d.churn_raw BETWEEN 0 AND 1, d.churn_raw, NULL)                  AS churn_risk_score,
    IFF(d.clv_raw >= 0, d.clv_raw, NULL)                                 AS customer_lifetime_value_inr,
    -- Data quality flags (TRUE = issue present)
    (d.signup_date IS NULL)                                              AS flag_signup_date_invalid,
    (d.signup_date > CURRENT_DATE())                                     AS flag_future_signup,
    (d.tenure_months > DATEDIFF('day', d.signup_date, CURRENT_DATE()) / 30.44 + 1) AS flag_tenure_inconsistent,
    (d.network_sat_raw IS NULL OR d.network_sat_raw NOT BETWEEN 1 AND 5) AS flag_satisfaction_invalid,
    (d.churn_raw IS NULL OR d.churn_raw NOT BETWEEN 0 AND 1)             AS flag_churn_invalid,
    (r.region_from_city IS NULL)                                         AS flag_city_not_in_reference,
    (COALESCE(d.region_raw, '') <> COALESCE(r.region_from_city, ''))     AS flag_region_differs_from_city,
    (d.source_row_count > 1)                                             AS flag_duplicate_source_row
FROM deduped d
LEFT JOIN CLEAN.REF_CITY_REGION r
       ON d.city = r.city;

-- ---------------------------------------------------------------------
-- 3. CAMPAIGN_INTERACTIONS
--    Steps: typed -> deduplicated -> normalised booleans -> joined to
--    profiles -> flagged. The final table keeps every row and adds
--    is_analysis_ready.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE CLEAN.CAMPAIGN_INTERACTIONS AS
WITH typed AS (
    SELECT
        TRIM(i.interaction_id)                                         AS interaction_id,
        TRIM(i.customer_id)                                            AS customer_id,
        TRIM(i.campaign_id)                                            AS campaign_id_raw,   -- unreliable, see audit
        TRIM(i.campaign_name)                                          AS campaign_name,     -- use this as the campaign key
        TRIM(i.campaign_type)                                          AS campaign_type,
        TRIM(i.campaign_objective)                                     AS campaign_objective, -- varies per interaction, not per campaign
        TRY_TO_DATE(TRIM(i.event_date), 'YYYY-MM-DD')                  AS event_date,
        TRIM(i.channel)                                                AS channel,
        UPPER(TRIM(i.message_variant))                                 AS message_variant,
        TRY_TO_NUMBER(TRIM(i.offer_discount_pct), 5, 2)                AS offer_discount_pct,
        TRY_TO_NUMBER(TRIM(i.offer_price_inr), 10, 2)                  AS offer_price_inr,
        TRY_TO_BOOLEAN(TRIM(i.delivery_status))                        AS delivery_success,
        TRY_TO_BOOLEAN(TRIM(i.opened))                                 AS opened,
        TRY_TO_BOOLEAN(TRIM(i.clicked))                                AS clicked,
        TRY_TO_BOOLEAN(TRIM(i.converted))                              AS converted,
        TRY_TO_NUMBER(TRIM(i.conversion_revenue_inr), 12, 2)           AS conversion_revenue_inr,
        TRY_TO_NUMBER(TRIM(i.impressions))                             AS impressions,
        TRY_TO_NUMBER(TRIM(i.click_count))                             AS click_count,
        TRY_TO_NUMBER(TRIM(i.session_duration_seconds))                AS session_duration_seconds,
        TRY_TO_BOOLEAN(TRIM(i.followup_required))                      AS followup_required,
        TRY_TO_BOOLEAN(TRIM(i.unsubscribe_flag))                       AS unsubscribe_flag,
        TRY_TO_NUMBER(TRIM(i.campaign_cost_inr), 10, 2)                AS campaign_cost_inr,
        COUNT(*) OVER (PARTITION BY TRIM(i.interaction_id))            AS source_row_count,
        COUNT(*) OVER (PARTITION BY TRIM(i.customer_id), TRIM(i.campaign_id),
                       TRY_TO_DATE(TRIM(i.event_date), 'YYYY-MM-DD'))  AS same_cust_camp_day_cnt
    FROM RAW.TELECOM_CAMPAIGN_INTERACTIONS i
),
deduped AS (
    SELECT *
    FROM typed
    QUALIFY ROW_NUMBER() OVER (PARTITION BY interaction_id ORDER BY event_date, customer_id) = 1
),
norm AS (
    -- Treat unparseable booleans as FALSE for logic checks. The flag
    -- flag_unparseable_value still records them, so they are not hidden.
    SELECT
        d.*,
        COALESCE(d.delivery_success, FALSE)     AS delivery_f,
        COALESCE(d.opened, FALSE)               AS opened_f,
        COALESCE(d.clicked, FALSE)              AS clicked_f,
        COALESCE(d.converted, FALSE)            AS converted_f,
        COALESCE(d.unsubscribe_flag, FALSE)     AS unsub_f,
        COALESCE(d.conversion_revenue_inr, 0)   AS revenue_f,
        COALESCE(d.click_count, 0)              AS clicks_f,
        COALESCE(d.impressions, 0)              AS impr_f,
        COALESCE(d.session_duration_seconds, 0) AS session_f,
        COALESCE(d.campaign_cost_inr, 0)        AS cost_f,
        c.customer_id                           AS profile_customer_id,
        c.signup_date                           AS customer_signup_date
    FROM deduped d
    LEFT JOIN CLEAN.CUSTOMER_PROFILES c
           ON d.customer_id = c.customer_id
),
flagged AS (
    SELECT
        n.*,
        -- ----- Hard issues: excluded from analysis -----
        (n.event_date IS NULL)                                                   AS flag_event_date_invalid,
        (n.delivery_success IS NULL OR n.opened IS NULL OR n.clicked IS NULL
         OR n.converted IS NULL OR n.unsubscribe_flag IS NULL
         OR n.conversion_revenue_inr IS NULL OR n.impressions IS NULL
         OR n.click_count IS NULL OR n.campaign_cost_inr IS NULL)                AS flag_unparseable_value,
        (n.profile_customer_id IS NULL)                                          AS flag_orphan_customer,
        (n.event_date < n.customer_signup_date)                                  AS flag_event_before_signup,
        (n.clicks_f > n.impr_f)                                                  AS flag_click_exceeds_impressions,
        (   (n.clicked_f AND NOT n.opened_f)
         OR (n.converted_f AND NOT n.clicked_f)
         OR (n.converted_f AND n.revenue_f <= 0)
         OR (NOT n.converted_f AND n.revenue_f > 0)
         OR (n.clicked_f <> (n.clicks_f > 0))
        )                                                                        AS flag_funnel_inconsistent,
        (NOT n.delivery_f AND (n.opened_f OR n.clicked_f OR n.converted_f))     AS flag_engaged_after_failed_delivery,
        -- ----- Soft issues: kept, review before reporting -----
        (NOT n.delivery_f AND n.cost_f > 0)                                      AS flag_cost_on_failed_delivery,
        (n.unsub_f AND (n.clicked_f OR n.converted_f))                           AS flag_engaged_after_unsubscribe,
        (n.session_f > 0 AND NOT n.clicked_f)                                    AS flag_session_without_click,
        (n.same_cust_camp_day_cnt > 1)                                           AS flag_same_cust_camp_day,
        (n.source_row_count > 1)                                                 AS flag_duplicate_pk_removed
    FROM norm n
)
SELECT
    f.interaction_id,
    f.customer_id,
    f.campaign_id_raw,
    f.campaign_name,
    f.campaign_type,
    f.campaign_objective,
    f.event_date,
    f.customer_signup_date,
    f.channel,
    f.message_variant,
    f.offer_discount_pct,
    f.offer_price_inr,
    f.delivery_success,
    f.opened,
    f.clicked,
    f.converted,
    f.conversion_revenue_inr,
    f.impressions,
    f.click_count,
    f.session_duration_seconds,
    f.followup_required,
    f.unsubscribe_flag,
    f.campaign_cost_inr,
    -- flags
    f.flag_event_date_invalid,
    f.flag_unparseable_value,
    f.flag_orphan_customer,
    f.flag_event_before_signup,
    f.flag_click_exceeds_impressions,
    f.flag_funnel_inconsistent,
    f.flag_engaged_after_failed_delivery,
    f.flag_cost_on_failed_delivery,
    f.flag_engaged_after_unsubscribe,
    f.flag_session_without_click,
    f.flag_same_cust_camp_day,
    f.flag_duplicate_pk_removed,
    -- Analysis rule: exclude any row with a hard issue. Change this in one place.
    NOT (  f.flag_event_date_invalid
        OR f.flag_unparseable_value
        OR f.flag_orphan_customer
        OR f.flag_event_before_signup
        OR f.flag_click_exceeds_impressions
        OR f.flag_funnel_inconsistent
        OR f.flag_engaged_after_failed_delivery
    ) AS is_analysis_ready
FROM flagged f;

-- ---------------------------------------------------------------------
-- 4. Analysis-ready view (joined to profiles)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW CLEAN.V_CAMPAIGN_INTERACTIONS_ANALYSIS AS
SELECT
    i.*,
    p.age_band,
    p.region_from_city,
    p.customer_segment,
    p.subscription_type,
    p.current_plan,
    p.device_type,
    p.tenure_months,
    p.monthly_spend_inr,
    p.churn_risk_score,
    p.customer_lifetime_value_inr
FROM CLEAN.CAMPAIGN_INTERACTIONS i
JOIN CLEAN.CUSTOMER_PROFILES p
  ON i.customer_id = p.customer_id
WHERE i.is_analysis_ready;

-- ---------------------------------------------------------------------
-- 5. Cleaning log: row counts before and after, and flag totals
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE CLEAN.CLEANING_LOG AS
SELECT
    'CUSTOMER_PROFILES'                                              AS table_name,
    (SELECT COUNT(*) FROM RAW.TELECOM_CUSTOMER_PROFILES)             AS raw_rows,
    (SELECT COUNT(*) FROM CLEAN.CUSTOMER_PROFILES)                   AS clean_rows,
    (SELECT COUNT_IF(flag_churn_invalid OR flag_satisfaction_invalid)
       FROM CLEAN.CUSTOMER_PROFILES)                                 AS rows_with_hard_flags,
    (SELECT COUNT_IF(flag_region_differs_from_city)
       FROM CLEAN.CUSTOMER_PROFILES)                                 AS rows_region_changed,
    CURRENT_TIMESTAMP()                                              AS run_ts
UNION ALL
SELECT
    'CAMPAIGN_INTERACTIONS',
    (SELECT COUNT(*) FROM RAW.TELECOM_CAMPAIGN_INTERACTIONS),
    (SELECT COUNT(*) FROM CLEAN.CAMPAIGN_INTERACTIONS),
    (SELECT COUNT_IF(NOT is_analysis_ready) FROM CLEAN.CAMPAIGN_INTERACTIONS),
    (SELECT COUNT_IF(flag_event_before_signup) FROM CLEAN.CAMPAIGN_INTERACTIONS),
    CURRENT_TIMESTAMP()
UNION ALL
SELECT
    'V_CAMPAIGN_INTERACTIONS_ANALYSIS (rows kept)',
    (SELECT COUNT(*) FROM RAW.TELECOM_CAMPAIGN_INTERACTIONS),
    (SELECT COUNT(*) FROM CLEAN.V_CAMPAIGN_INTERACTIONS_ANALYSIS),
    NULL,
    NULL,
    CURRENT_TIMESTAMP();

-- ---------------------------------------------------------------------
-- 6. Post-clean checks (should all return 0 unless noted)
-- ---------------------------------------------------------------------
-- Primary keys unique
SELECT 'customer_id duplicates' AS check_name, COUNT(*) - COUNT(DISTINCT customer_id) AS value
FROM CLEAN.CUSTOMER_PROFILES
UNION ALL
SELECT 'interaction_id duplicates', COUNT(*) - COUNT(DISTINCT interaction_id)
FROM CLEAN.CAMPAIGN_INTERACTIONS
UNION ALL
-- Every interaction has a profile
SELECT 'interactions without profile', COUNT_IF(flag_orphan_customer)
FROM CLEAN.CAMPAIGN_INTERACTIONS
UNION ALL
-- One region per city after cleaning
SELECT 'cities with >1 region_from_city', COUNT(*)
FROM (SELECT city FROM CLEAN.CUSTOMER_PROFILES GROUP BY city HAVING COUNT(DISTINCT region_from_city) > 1)
UNION ALL
-- Booleans are not NULL where they should not be
SELECT 'null booleans in interactions', COUNT_IF(opened IS NULL OR clicked IS NULL OR converted IS NULL)
FROM CLEAN.CAMPAIGN_INTERACTIONS
UNION ALL
-- Converted rows must have revenue (expected 0 with this data)
SELECT 'converted with zero revenue', COUNT_IF(converted AND COALESCE(conversion_revenue_inr, 0) <= 0)
FROM CLEAN.CAMPAIGN_INTERACTIONS;

-- Breakdown of soft and hard flags (for review)
SELECT
    COUNT_IF(flag_event_before_signup)             AS event_before_signup,
    COUNT_IF(flag_click_exceeds_impressions)       AS click_exceeds_impressions,
    COUNT_IF(flag_funnel_inconsistent)             AS funnel_inconsistent,
    COUNT_IF(flag_engaged_after_failed_delivery)   AS engaged_after_failed_delivery,
    COUNT_IF(flag_cost_on_failed_delivery)         AS cost_on_failed_delivery,
    COUNT_IF(flag_engaged_after_unsubscribe)       AS engaged_after_unsubscribe,
    COUNT_IF(flag_session_without_click)           AS session_without_click,
    COUNT_IF(is_analysis_ready)                    AS analysis_ready_rows,
    COUNT(*)                                       AS total_rows
FROM CLEAN.CAMPAIGN_INTERACTIONS;

SELECT * FROM CLEAN.CLEANING_LOG;
