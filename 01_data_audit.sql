-- ---------------------------------------------------------------------
-- 1. Database
-- ---------------------------------------------------------------------
USE DATABASE MARKETING_DB;
CREATE SCHEMA IF NOT EXISTS RAW;
CREATE SCHEMA IF NOT EXISTS AUDIT;


-- ---------------------------------------------------------------------
-- 2. Audit results table
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS AUDIT.DQ_RESULTS (
    run_id          VARCHAR,
    run_ts          TIMESTAMP_NTZ,
    table_name      VARCHAR,
    check_name      VARCHAR,
    check_category  VARCHAR,   -- COMPLETENESS, UNIQUENESS, INTEGRITY, VALIDITY, CONSISTENCY, FUNNEL, ACCURACY
    severity        VARCHAR,   -- CRITICAL, HIGH, MEDIUM, LOW
    failing_rows    NUMBER,
    total_rows      NUMBER,
    details         VARCHAR
);

-- =====================================================================
-- 3. Work tables: typed, standardised views of the raw data
--    Built once so every check reads the same definitions.
-- =====================================================================

-- ---------- 3a. Interactions ----------
CREATE OR REPLACE TRANSIENT TABLE AUDIT.WK_INTERACTIONS AS
WITH base AS (
    SELECT
        TRIM(i.interaction_id)                                   AS interaction_id,
        TRIM(i.customer_id)                                      AS customer_id,
        TRIM(i.campaign_id)                                      AS campaign_id,
        TRIM(i.campaign_name)                                    AS campaign_name,
        TRIM(i.campaign_type)                                    AS campaign_type,
        TRIM(i.campaign_objective)                               AS campaign_objective,
        TRIM(i.channel)                                          AS channel,
        TRIM(i.message_variant)                                  AS message_variant,
        COALESCE(UPPER(TRIM(i.delivery_status)), '<NULL>')       AS delivery_std,
        COALESCE(UPPER(TRIM(i.opened)), '<NULL>')                AS opened_std,
        COALESCE(UPPER(TRIM(i.clicked)), '<NULL>')               AS clicked_std,
        COALESCE(UPPER(TRIM(i.converted)), '<NULL>')             AS converted_std,
        COALESCE(UPPER(TRIM(i.followup_required)), '<NULL>')     AS followup_std,
        COALESCE(UPPER(TRIM(i.unsubscribe_flag)), '<NULL>')      AS unsub_std,
        TRY_TO_DATE(TRIM(i.event_date), 'YYYY-MM-DD')            AS event_dt,
        TRY_TO_NUMBER(TRIM(i.offer_discount_pct))                AS disc_pct,
        TRY_TO_NUMBER(TRIM(i.offer_price_inr), 10, 2)            AS offer_price,
        TRY_TO_NUMBER(TRIM(i.conversion_revenue_inr), 12, 2)     AS revenue,
        TRY_TO_NUMBER(TRIM(i.impressions))                       AS impressions_n,
        TRY_TO_NUMBER(TRIM(i.click_count))                       AS click_count_n,
        TRY_TO_NUMBER(TRIM(i.session_duration_seconds))          AS session_s,
        TRY_TO_NUMBER(TRIM(i.campaign_cost_inr), 10, 2)          AS cost_inr,
        TRY_TO_DATE(TRIM(p.signup_date), 'YYYY-MM-DD')           AS signup_dt,
        (p.customer_id IS NOT NULL)                              AS has_profile
    FROM RAW.TELECOM_CAMPAIGN_INTERACTIONS i
    LEFT JOIN RAW.TELECOM_CUSTOMER_PROFILES p
           ON TRIM(i.customer_id) = TRIM(p.customer_id)
),
map_id AS (     -- does one campaign_id point to more than one campaign name?
    SELECT campaign_id, COUNT(DISTINCT campaign_name) AS names_per_id
    FROM base
    GROUP BY campaign_id
),
map_name AS (   -- does one campaign name point to more than one campaign type?
    SELECT campaign_name, COUNT(DISTINCT campaign_type) AS types_per_name
    FROM base
    GROUP BY campaign_name
),
keyed AS (
    SELECT
        b.*,
        COUNT(*) OVER (PARTITION BY b.interaction_id)                          AS pk_cnt,
        COUNT(*) OVER (PARTITION BY b.customer_id, b.campaign_id, b.event_dt)  AS dup_cust_camp_day_cnt
    FROM base b
)
SELECT
    k.*,
    m1.names_per_id,
    m2.types_per_name
FROM keyed k
LEFT JOIN map_id   m1 ON k.campaign_id   = m1.campaign_id
LEFT JOIN map_name m2 ON k.campaign_name = m2.campaign_name;

-- ---------- 3b. Profiles ----------
CREATE OR REPLACE TRANSIENT TABLE AUDIT.WK_PROFILES AS
WITH base AS (
    SELECT
        TRIM(customer_id)                                        AS customer_id,
        TRIM(age_band)                                           AS age_band,
        TRIM(city)                                               AS city,
        TRIM(region)                                             AS region,
        TRIM(customer_segment)                                   AS customer_segment,
        TRIM(subscription_type)                                  AS subscription_type,
        TRIM(current_plan)                                       AS current_plan,
        TRY_TO_DATE(TRIM(signup_date), 'YYYY-MM-DD')             AS signup_dt,
        TRY_TO_NUMBER(TRIM(tenure_months), 10, 1)                AS tenure_m,
        TRY_TO_NUMBER(TRIM(monthly_spend_inr), 12, 2)            AS spend_inr,
        TRY_TO_NUMBER(TRIM(avg_data_usage_gb), 10, 2)            AS data_gb,
        TRY_TO_NUMBER(TRIM(avg_voice_minutes), 10, 0)            AS voice_min,
        TRY_TO_NUMBER(TRIM(monthly_sms_count), 10, 0)            AS sms_cnt,
        TRIM(device_type)                                        AS device_type,
        TRIM(preferred_channel)                                  AS preferred_channel,
        COALESCE(UPPER(TRIM(app_user)), '<NULL>')                AS app_user_std,
        COALESCE(UPPER(TRIM(autopay_enabled)), '<NULL>')         AS autopay_std,
        TRY_TO_NUMBER(TRIM(support_calls_90d), 10, 0)            AS support_calls,
        TRY_TO_NUMBER(TRIM(complaints_90d), 10, 0)               AS complaints,
        TRY_TO_NUMBER(TRIM(network_satisfaction_score), 10, 0)   AS network_sat,
        TRY_TO_NUMBER(TRIM(churn_risk_score), 10, 4)             AS churn_risk,
        TRY_TO_NUMBER(TRIM(customer_lifetime_value_inr), 14, 2)  AS clv_inr
    FROM RAW.TELECOM_CUSTOMER_PROFILES
),
city_map AS (   -- does one city appear in more than one region?
    SELECT city, COUNT(DISTINCT region) AS regions_per_city
    FROM base
    GROUP BY city
)
SELECT
    b.*,
    COUNT(*) OVER (PARTITION BY b.customer_id) AS pk_cnt,
    c.regions_per_city
FROM base b
LEFT JOIN city_map c ON b.city = c.city;

-- =====================================================================
-- 4. Completeness: blank or NULL counts for every column (both tables)
--    UNPIVOT turns one wide row into one result row per column.
-- =====================================================================
INSERT INTO AUDIT.DQ_RESULTS
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS',
       'blank_or_null', 'COMPLETENESS', 'HIGH', blank_cnt, total_rows,
       'Column: ' || column_name
FROM (
    SELECT
        COUNT(*) AS total_rows,
        COUNT_IF(interaction_id IS NULL OR TRIM(interaction_id) = '')                 AS interaction_id,
        COUNT_IF(customer_id IS NULL OR TRIM(customer_id) = '')                       AS customer_id,
        COUNT_IF(campaign_id IS NULL OR TRIM(campaign_id) = '')                       AS campaign_id,
        COUNT_IF(campaign_name IS NULL OR TRIM(campaign_name) = '')                   AS campaign_name,
        COUNT_IF(campaign_type IS NULL OR TRIM(campaign_type) = '')                   AS campaign_type,
        COUNT_IF(campaign_objective IS NULL OR TRIM(campaign_objective) = '')         AS campaign_objective,
        COUNT_IF(event_date IS NULL OR TRIM(event_date) = '')                         AS event_date,
        COUNT_IF(channel IS NULL OR TRIM(channel) = '')                               AS channel,
        COUNT_IF(message_variant IS NULL OR TRIM(message_variant) = '')               AS message_variant,
        COUNT_IF(offer_discount_pct IS NULL OR TRIM(offer_discount_pct) = '')         AS offer_discount_pct,
        COUNT_IF(offer_price_inr IS NULL OR TRIM(offer_price_inr) = '')               AS offer_price_inr,
        COUNT_IF(delivery_status IS NULL OR TRIM(delivery_status) = '')               AS delivery_status,
        COUNT_IF(opened IS NULL OR TRIM(opened) = '')                                 AS opened,
        COUNT_IF(clicked IS NULL OR TRIM(clicked) = '')                               AS clicked,
        COUNT_IF(converted IS NULL OR TRIM(converted) = '')                           AS converted,
        COUNT_IF(conversion_revenue_inr IS NULL OR TRIM(conversion_revenue_inr) = '') AS conversion_revenue_inr,
        COUNT_IF(impressions IS NULL OR TRIM(impressions) = '')                       AS impressions,
        COUNT_IF(click_count IS NULL OR TRIM(click_count) = '')                       AS click_count,
        COUNT_IF(session_duration_seconds IS NULL OR TRIM(session_duration_seconds) = '') AS session_duration_seconds,
        COUNT_IF(followup_required IS NULL OR TRIM(followup_required) = '')           AS followup_required,
        COUNT_IF(unsubscribe_flag IS NULL OR TRIM(unsubscribe_flag) = '')             AS unsubscribe_flag,
        COUNT_IF(campaign_cost_inr IS NULL OR TRIM(campaign_cost_inr) = '')           AS campaign_cost_inr
    FROM RAW.TELECOM_CAMPAIGN_INTERACTIONS
)
UNPIVOT (blank_cnt FOR column_name IN (
    interaction_id, customer_id, campaign_id, campaign_name, campaign_type,
    campaign_objective, event_date, channel, message_variant, offer_discount_pct,
    offer_price_inr, delivery_status, opened, clicked, converted,
    conversion_revenue_inr, impressions, click_count, session_duration_seconds,
    followup_required, unsubscribe_flag, campaign_cost_inr));

INSERT INTO AUDIT.DQ_RESULTS
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES',
       'blank_or_null', 'COMPLETENESS', 'HIGH', blank_cnt, total_rows,
       'Column: ' || column_name
FROM (
    SELECT
        COUNT(*) AS total_rows,
        COUNT_IF(customer_id IS NULL OR TRIM(customer_id) = '')                       AS customer_id,
        COUNT_IF(age_band IS NULL OR TRIM(age_band) = '')                             AS age_band,
        COUNT_IF(city IS NULL OR TRIM(city) = '')                                     AS city,
        COUNT_IF(region IS NULL OR TRIM(region) = '')                                 AS region,
        COUNT_IF(customer_segment IS NULL OR TRIM(customer_segment) = '')             AS customer_segment,
        COUNT_IF(subscription_type IS NULL OR TRIM(subscription_type) = '')           AS subscription_type,
        COUNT_IF(current_plan IS NULL OR TRIM(current_plan) = '')                     AS current_plan,
        COUNT_IF(signup_date IS NULL OR TRIM(signup_date) = '')                       AS signup_date,
        COUNT_IF(tenure_months IS NULL OR TRIM(tenure_months) = '')                   AS tenure_months,
        COUNT_IF(monthly_spend_inr IS NULL OR TRIM(monthly_spend_inr) = '')           AS monthly_spend_inr,
        COUNT_IF(avg_data_usage_gb IS NULL OR TRIM(avg_data_usage_gb) = '')           AS avg_data_usage_gb,
        COUNT_IF(avg_voice_minutes IS NULL OR TRIM(avg_voice_minutes) = '')           AS avg_voice_minutes,
        COUNT_IF(monthly_sms_count IS NULL OR TRIM(monthly_sms_count) = '')           AS monthly_sms_count,
        COUNT_IF(device_type IS NULL OR TRIM(device_type) = '')                       AS device_type,
        COUNT_IF(preferred_channel IS NULL OR TRIM(preferred_channel) = '')           AS preferred_channel,
        COUNT_IF(app_user IS NULL OR TRIM(app_user) = '')                             AS app_user,
        COUNT_IF(autopay_enabled IS NULL OR TRIM(autopay_enabled) = '')               AS autopay_enabled,
        COUNT_IF(support_calls_90d IS NULL OR TRIM(support_calls_90d) = '')           AS support_calls_90d,
        COUNT_IF(complaints_90d IS NULL OR TRIM(complaints_90d) = '')                 AS complaints_90d,
        COUNT_IF(network_satisfaction_score IS NULL OR TRIM(network_satisfaction_score) = '') AS network_satisfaction_score,
        COUNT_IF(churn_risk_score IS NULL OR TRIM(churn_risk_score) = '')             AS churn_risk_score,
        COUNT_IF(customer_lifetime_value_inr IS NULL OR TRIM(customer_lifetime_value_inr) = '') AS customer_lifetime_value_inr
    FROM RAW.TELECOM_CUSTOMER_PROFILES
)
UNPIVOT (blank_cnt FOR column_name IN (
    customer_id, age_band, city, region, customer_segment, subscription_type,
    current_plan, signup_date, tenure_months, monthly_spend_inr, avg_data_usage_gb,
    avg_voice_minutes, monthly_sms_count, device_type, preferred_channel, app_user,
    autopay_enabled, support_calls_90d, complaints_90d, network_satisfaction_score,
    churn_risk_score, customer_lifetime_value_inr));

-- =====================================================================
-- 5. Interaction checks
-- =====================================================================
INSERT INTO AUDIT.DQ_RESULTS
-- ----- Uniqueness / integrity -----
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'pk_blank', 'UNIQUENESS', 'CRITICAL',
       COUNT_IF(interaction_id IS NULL OR interaction_id = ''), COUNT(*), 'interaction_id is the primary key'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'pk_duplicate', 'UNIQUENESS', 'CRITICAL',
       COUNT_IF(pk_cnt > 1), COUNT(*), 'interaction_id appears more than once'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'orphan_customer', 'INTEGRITY', 'HIGH',
       COUNT_IF(NOT has_profile), COUNT(*), 'customer_id not found in customer profiles'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'possible_duplicate_event', 'UNIQUENESS', 'MEDIUM',
       COUNT_IF(dup_cust_camp_day_cnt > 1), COUNT(*),
       'Same customer + campaign_id + date more than once. Review: campaign_id is ambiguous (see campaign_id_ambiguous)'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
-- ----- Campaign mapping -----
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'campaign_id_ambiguous', 'CONSISTENCY', 'CRITICAL',
       COUNT_IF(names_per_id > 1), COUNT(*),
       'campaign_id maps to more than one campaign_name. Do not use campaign_id as a campaign key'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'campaign_name_type_mismatch', 'CONSISTENCY', 'HIGH',
       COUNT_IF(types_per_name > 1), COUNT(*), 'campaign_name maps to more than one campaign_type'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
-- ----- Dates -----
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'event_date_unparseable', 'VALIDITY', 'CRITICAL',
       COUNT_IF(event_dt IS NULL), COUNT(*), 'event_date is not a valid YYYY-MM-DD date'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'event_date_in_future', 'VALIDITY', 'HIGH',
       COUNT_IF(event_dt > CURRENT_DATE()), COUNT(*), 'event_date is after the run date'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'event_before_signup', 'CONSISTENCY', 'HIGH',
       COUNT_IF(event_dt < signup_dt), COUNT(*),
       'Campaign event dated before the customer signup_date. Confirm with source system (re-activation vs bad date)'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
-- ----- Domain / validity -----
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'invalid_yes_no_value', 'VALIDITY', 'HIGH',
       COUNT_IF(delivery_std NOT IN ('YES','NO') OR opened_std NOT IN ('YES','NO') OR clicked_std NOT IN ('YES','NO')
             OR converted_std NOT IN ('YES','NO') OR followup_std NOT IN ('YES','NO') OR unsub_std NOT IN ('YES','NO')),
       COUNT(*), 'delivery_status, opened, clicked, converted, followup_required, unsubscribe_flag must be Yes/No'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'invalid_channel', 'VALIDITY', 'MEDIUM',
       COUNT_IF(channel NOT IN ('App','Website','Retail Store','Partner','Call Center')), COUNT(*), 'channel outside allowed list'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'invalid_message_variant', 'VALIDITY', 'MEDIUM',
       COUNT_IF(message_variant NOT IN ('A','B','C')), COUNT(*), 'message_variant must be A, B or C'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'invalid_objective', 'VALIDITY', 'MEDIUM',
       COUNT_IF(campaign_objective NOT IN ('Acquisition','Retention','Upsell','Cross-sell','Engagement')), COUNT(*),
       'campaign_objective outside allowed list'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'non_numeric_or_blank_value', 'VALIDITY', 'HIGH',
       COUNT_IF(disc_pct IS NULL OR offer_price IS NULL OR revenue IS NULL OR impressions_n IS NULL
             OR click_count_n IS NULL OR session_s IS NULL OR cost_inr IS NULL), COUNT(*),
       'Numeric fields that failed to parse or are blank'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'negative_value', 'ACCURACY', 'HIGH',
       COUNT_IF(revenue < 0 OR cost_inr < 0 OR click_count_n < 0 OR session_s < 0 OR offer_price < 0), COUNT(*),
       'Revenue, cost, clicks, session or price is negative'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'discount_out_of_range', 'ACCURACY', 'HIGH',
       COUNT_IF(disc_pct < 0 OR disc_pct > 100), COUNT(*), 'offer_discount_pct must be between 0 and 100'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
-- ----- Funnel logic -----
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'clicked_without_open', 'FUNNEL', 'HIGH',
       COUNT_IF(clicked_std = 'YES' AND opened_std <> 'YES'), COUNT(*), 'Clicked = Yes but opened = No'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'converted_without_click', 'FUNNEL', 'HIGH',
       COUNT_IF(converted_std = 'YES' AND clicked_std <> 'YES'), COUNT(*), 'Converted = Yes but clicked = No'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'converted_zero_revenue', 'FUNNEL', 'HIGH',
       COUNT_IF(converted_std = 'YES' AND revenue <= 0), COUNT(*), 'Converted = Yes but conversion_revenue_inr is zero'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'revenue_without_conversion', 'FUNNEL', 'HIGH',
       COUNT_IF(converted_std <> 'YES' AND revenue > 0), COUNT(*), 'Revenue recorded but converted = No'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'click_flag_vs_click_count', 'FUNNEL', 'HIGH',
       COUNT_IF((clicked_std = 'YES' AND click_count_n = 0) OR (clicked_std <> 'YES' AND click_count_n > 0)), COUNT(*),
       'clicked flag disagrees with click_count'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'clicks_exceed_impressions', 'FUNNEL', 'HIGH',
       COUNT_IF(click_count_n > impressions_n), COUNT(*), 'click_count is greater than impressions'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'engaged_after_failed_delivery', 'FUNNEL', 'CRITICAL',
       COUNT_IF(delivery_std = 'NO' AND (opened_std = 'YES' OR clicked_std = 'YES' OR converted_std = 'YES')), COUNT(*),
       'delivery_status = No but opened, clicked or converted'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'cost_on_failed_delivery', 'CONSISTENCY', 'MEDIUM',
       COUNT_IF(delivery_std = 'NO' AND cost_inr > 0), COUNT(*),
       'Campaign cost recorded for undelivered messages. Confirm whether cost is sunk'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'engaged_after_unsubscribe', 'CONSISTENCY', 'MEDIUM',
       COUNT_IF(unsub_std = 'YES' AND (clicked_std = 'YES' OR converted_std = 'YES')), COUNT(*),
       'Customer clicked or converted on an interaction flagged as unsubscribed'
FROM AUDIT.WK_INTERACTIONS
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CAMPAIGN_INTERACTIONS', 'session_without_click', 'FUNNEL', 'LOW',
       COUNT_IF(session_s > 0 AND clicked_std <> 'YES'), COUNT(*),
       'Session time recorded without a click. May be legitimate (site visit outside the campaign link). Informational'
FROM AUDIT.WK_INTERACTIONS;

-- =====================================================================
-- 6. Profile checks
-- =====================================================================
INSERT INTO AUDIT.DQ_RESULTS
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES', 'pk_blank', 'UNIQUENESS', 'CRITICAL',
       COUNT_IF(customer_id IS NULL OR customer_id = ''), COUNT(*), 'customer_id is the primary key'
FROM AUDIT.WK_PROFILES
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES', 'pk_duplicate', 'UNIQUENESS', 'CRITICAL',
       COUNT_IF(pk_cnt > 1), COUNT(*), 'customer_id appears more than once'
FROM AUDIT.WK_PROFILES
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES', 'signup_date_unparseable', 'VALIDITY', 'CRITICAL',
       COUNT_IF(signup_dt IS NULL), COUNT(*), 'signup_date is not a valid YYYY-MM-DD date'
FROM AUDIT.WK_PROFILES
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES', 'signup_date_in_future', 'VALIDITY', 'HIGH',
       COUNT_IF(signup_dt > CURRENT_DATE()), COUNT(*), 'signup_date is after the run date'
FROM AUDIT.WK_PROFILES
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES', 'tenure_exceeds_signup_age', 'CONSISTENCY', 'HIGH',
       COUNT_IF(tenure_m > DATEDIFF('day', signup_dt, CURRENT_DATE()) / 30.44 + 1), COUNT(*),
       'tenure_months is more than one month longer than time elapsed since signup'
FROM AUDIT.WK_PROFILES
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES', 'non_numeric_or_blank_value', 'VALIDITY', 'HIGH',
       COUNT_IF(tenure_m IS NULL OR spend_inr IS NULL OR data_gb IS NULL OR voice_min IS NULL OR sms_cnt IS NULL
             OR support_calls IS NULL OR complaints IS NULL OR network_sat IS NULL OR churn_risk IS NULL OR clv_inr IS NULL),
       COUNT(*), 'Numeric fields that failed to parse or are blank'
FROM AUDIT.WK_PROFILES
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES', 'negative_or_zero_value', 'ACCURACY', 'HIGH',
       COUNT_IF(spend_inr <= 0 OR data_gb < 0 OR voice_min < 0 OR sms_cnt < 0 OR clv_inr < 0
             OR support_calls < 0 OR complaints < 0 OR tenure_m < 0), COUNT(*),
       'Spend, usage, counts, tenure or CLV is zero or negative'
FROM AUDIT.WK_PROFILES
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES', 'churn_score_out_of_range', 'ACCURACY', 'HIGH',
       COUNT_IF(churn_risk < 0 OR churn_risk > 1), COUNT(*), 'churn_risk_score must be between 0 and 1'
FROM AUDIT.WK_PROFILES
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES', 'satisfaction_out_of_range', 'ACCURACY', 'HIGH',
       COUNT_IF(network_sat < 1 OR network_sat > 5), COUNT(*), 'network_satisfaction_score must be 1 to 5'
FROM AUDIT.WK_PROFILES
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES', 'invalid_age_band', 'VALIDITY', 'MEDIUM',
       COUNT_IF(age_band NOT IN ('18-24','25-34','35-44','45-54','55+')), COUNT(*), 'age_band outside allowed list'
FROM AUDIT.WK_PROFILES
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES', 'invalid_region', 'VALIDITY', 'MEDIUM',
       COUNT_IF(region NOT IN ('North','South','East','West','Central')), COUNT(*), 'region outside allowed list'
FROM AUDIT.WK_PROFILES
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES', 'invalid_segment', 'VALIDITY', 'MEDIUM',
       COUNT_IF(customer_segment NOT IN ('Digital Native','Business','Heavy Data','Value Seeker','Family')), COUNT(*),
       'customer_segment outside allowed list'
FROM AUDIT.WK_PROFILES
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES', 'invalid_subscription_type', 'VALIDITY', 'MEDIUM',
       COUNT_IF(subscription_type NOT IN ('Prepaid','Postpaid','Family','Business','Data-only')), COUNT(*),
       'subscription_type outside allowed list'
FROM AUDIT.WK_PROFILES
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES', 'invalid_plan', 'VALIDITY', 'MEDIUM',
       COUNT_IF(current_plan NOT IN ('Basic 199','Smart 399','Max 799','Unlimited 599','Family 999')), COUNT(*),
       'current_plan outside allowed list'
FROM AUDIT.WK_PROFILES
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES', 'invalid_device_type', 'VALIDITY', 'MEDIUM',
       COUNT_IF(device_type NOT IN ('Android','iOS','Feature Phone')), COUNT(*), 'device_type outside allowed list'
FROM AUDIT.WK_PROFILES
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES', 'invalid_preferred_channel', 'VALIDITY', 'MEDIUM',
       COUNT_IF(preferred_channel NOT IN ('App','Website','Retail Store','Partner','Call Center')), COUNT(*),
       'preferred_channel outside allowed list'
FROM AUDIT.WK_PROFILES
UNION ALL
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES', 'invalid_yes_no_value', 'VALIDITY', 'HIGH',
       COUNT_IF(app_user_std NOT IN ('YES','NO') OR autopay_std NOT IN ('YES','NO')), COUNT(*),
       'app_user and autopay_enabled must be Yes/No'
FROM AUDIT.WK_PROFILES
UNION ALL
-- ----- Cross-field consistency -----
SELECT $RUN_ID, CURRENT_TIMESTAMP(), 'TELECOM_CUSTOMER_PROFILES', 'city_spans_multiple_regions', 'CONSISTENCY', 'HIGH',
       COUNT_IF(regions_per_city > 1), COUNT(*),
       'A city appears in more than one region, so region is not derived from city. Use a city-to-region reference'
FROM AUDIT.WK_PROFILES;

-- =====================================================================
-- 7. Numeric profile (distribution and IQR fences) for key measures.
--    Outliers are reported, not removed. The cleaning script keeps them.
-- =====================================================================
CREATE OR REPLACE TABLE AUDIT.NUMERIC_PROFILE AS
SELECT *,
       p25 - 1.5 * (p75 - p25) AS lower_fence,
       p75 + 1.5 * (p75 - p25) AS upper_fence
FROM (
    SELECT 'TELECOM_CUSTOMER_PROFILES' AS table_name, 'monthly_spend_inr' AS column_name,
           MIN(spend_inr) AS min_v, APPROX_PERCENTILE(spend_inr, 0.25) AS p25,
           APPROX_PERCENTILE(spend_inr, 0.50) AS p50, APPROX_PERCENTILE(spend_inr, 0.75) AS p75,
           MAX(spend_inr) AS max_v, AVG(spend_inr) AS mean_v, STDDEV(spend_inr) AS sd_v,
           COUNT_IF(spend_inr IS NULL) AS null_cnt, COUNT(*) AS total_rows
    FROM AUDIT.WK_PROFILES
    UNION ALL
    SELECT 'TELECOM_CUSTOMER_PROFILES', 'avg_data_usage_gb',
           MIN(data_gb), APPROX_PERCENTILE(data_gb, 0.25), APPROX_PERCENTILE(data_gb, 0.50),
           APPROX_PERCENTILE(data_gb, 0.75), MAX(data_gb), AVG(data_gb), STDDEV(data_gb),
           COUNT_IF(data_gb IS NULL), COUNT(*)
    FROM AUDIT.WK_PROFILES
    UNION ALL
    SELECT 'TELECOM_CUSTOMER_PROFILES', 'customer_lifetime_value_inr',
           MIN(clv_inr), APPROX_PERCENTILE(clv_inr, 0.25), APPROX_PERCENTILE(clv_inr, 0.50),
           APPROX_PERCENTILE(clv_inr, 0.75), MAX(clv_inr), AVG(clv_inr), STDDEV(clv_inr),
           COUNT_IF(clv_inr IS NULL), COUNT(*)
    FROM AUDIT.WK_PROFILES
    UNION ALL
    SELECT 'TELECOM_CAMPAIGN_INTERACTIONS', 'conversion_revenue_inr',
           MIN(revenue), APPROX_PERCENTILE(revenue, 0.25), APPROX_PERCENTILE(revenue, 0.50),
           APPROX_PERCENTILE(revenue, 0.75), MAX(revenue), AVG(revenue), STDDEV(revenue),
           COUNT_IF(revenue IS NULL), COUNT(*)
    FROM AUDIT.WK_INTERACTIONS
    UNION ALL
    SELECT 'TELECOM_CAMPAIGN_INTERACTIONS', 'session_duration_seconds',
           MIN(session_s), APPROX_PERCENTILE(session_s, 0.25), APPROX_PERCENTILE(session_s, 0.50),
           APPROX_PERCENTILE(session_s, 0.75), MAX(session_s), AVG(session_s), STDDEV(session_s),
           COUNT_IF(session_s IS NULL), COUNT(*)
    FROM AUDIT.WK_INTERACTIONS
    UNION ALL
    SELECT 'TELECOM_CAMPAIGN_INTERACTIONS', 'campaign_cost_inr',
           MIN(cost_inr), APPROX_PERCENTILE(cost_inr, 0.25), APPROX_PERCENTILE(cost_inr, 0.50),
           APPROX_PERCENTILE(cost_inr, 0.75), MAX(cost_inr), AVG(cost_inr), STDDEV(cost_inr),
           COUNT_IF(cost_inr IS NULL), COUNT(*)
    FROM AUDIT.WK_INTERACTIONS
);

-- =====================================================================
-- 8. Summary views
-- =====================================================================
CREATE OR REPLACE VIEW AUDIT.V_DQ_SUMMARY AS
SELECT
    run_id,
    table_name,
    check_category,
    check_name,
    severity,
    total_rows,
    failing_rows,
    ROUND(100 * failing_rows / NULLIF(total_rows, 0), 2) AS failing_pct,
    CASE WHEN failing_rows = 0 THEN 'PASS' ELSE 'FAIL' END AS status,
    details
FROM AUDIT.DQ_RESULTS;

CREATE OR REPLACE VIEW AUDIT.V_DQ_FAILURES AS
SELECT *
FROM AUDIT.V_DQ_SUMMARY
WHERE status = 'FAIL'
  AND check_name <> 'blank_or_null'   -- completeness is reviewed separately
  AND run_id = (SELECT MAX(run_id) FROM AUDIT.DQ_RESULTS);

-- ---------------------------------------------------------------------
-- 9. Review the results
-- ---------------------------------------------------------------------
-- Failures, most severe first
SELECT *
FROM AUDIT.V_DQ_FAILURES
ORDER BY
    CASE severity WHEN 'CRITICAL' THEN 1 WHEN 'HIGH' THEN 2 WHEN 'MEDIUM' THEN 3 ELSE 4 END,
    failing_rows DESC;

-- Every check, including passes (for the audit trail)
SELECT * FROM AUDIT.V_DQ_SUMMARY WHERE run_id = $RUN_ID ORDER BY table_name, check_category, check_name;

-- Numeric distribution and outlier fences
SELECT * FROM AUDIT.NUMERIC_PROFILE;

-- Region vs city cross-tab (evidence for the city_spans_multiple_regions finding)
SELECT city, region, COUNT(*) AS customers
FROM AUDIT.WK_PROFILES
GROUP BY city, region
ORDER BY city, region;
