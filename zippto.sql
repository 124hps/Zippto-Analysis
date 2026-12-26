

CREATE TABLE orders (
    order_id VARCHAR(30),
    customer_id VARCHAR(30),
    store_id VARCHAR(30),
    rider_id VARCHAR(30),
    city VARCHAR(50),
    created_at VARCHAR(40),
    source_system VARCHAR(30),
    status VARCHAR(30),
    gmv NUMERIC(12,2),
    discount NUMERIC(12,2),
    delivery_fee NUMERIC(12,2),
    promo_code VARCHAR(50),
    promised_minutes INTEGER,
    delivered_minutes NUMERIC(8,2),
    is_test VARCHAR(10)
);



CREATE TABLE customers (
    customer_id VARCHAR(30),
    city VARCHAR(50),
    signup_date DATE
);



CREATE TABLE stores (
    store_id VARCHAR(30),
    city VARCHAR(50),
    night_enabled VARCHAR(10)
);


CREATE TABLE riders (
    rider_id VARCHAR(30),
    city VARCHAR(50)
);


CREATE TABLE experiment_assignment (
    customer_id VARCHAR(30),
    experiment_group VARCHAR(30),
    assigned_at DATE
);


CREATE TABLE cost_rider_by_hour (
    hour INTEGER,
    rider_cost_per_order NUMERIC(10,2)
);



CREATE TABLE cost_parameters (
    gross_margin_on_goods NUMERIC(5,2),
    packaging_cost_per_order NUMERIC(10,2),
    night_store_cost_per_store_per_night NUMERIC(10,2)
);

INSERT INTO cost_parameters
VALUES (0.22, 7.00, 2300.00);

-- Total records

SELECT COUNT(*) AS total_orders
FROM orders;

SELECT COUNT(*) AS total_customers
FROM customers;

SELECT COUNT(*) AS total_stores
FROM stores;

SELECT COUNT(*) AS total_riders
FROM riders;

SELECT COUNT(*) AS total_experiment_users
FROM experiment_assignment;

SELECT COUNT(*) AS total_hourly_cost_records
FROM cost_rider_by_hour;

-- Check duplicate order IDs

SELECT
    COUNT(*) AS total_rows,
    COUNT(DISTINCT order_id) AS unique_order_ids,
    COUNT(*) - COUNT(DISTINCT order_id) AS duplicate_extra_rows
FROM orders;

-- Check test orders
SELECT
    is_test,
    COUNT(*) AS total_records
FROM orders;

-- Check city spelling variations

SELECT
    city,
    COUNT(*) AS total_records
FROM orders
GROUP BY city
ORDER BY city;

-- Check timestamp sources

SELECT
    source_system,
    COUNT(*) AS total_records
FROM orders
GROUP BY source_system;

-- Check duplicate records
SELECT
    order_id,
    COUNT(*) AS duplicate_count
FROM orders
GROUP BY order_id
HAVING COUNT(*) > 1
ORDER BY duplicate_count DESC;

-- Create a deduplicated table
CREATE TABLE orders_deduplicated AS

SELECT *
FROM (
    SELECT
        *,
        ROW_NUMBER() OVER (
            PARTITION BY order_id
            ORDER BY
                CASE
                    WHEN source_system = 'app' THEN 1
                    ELSE 2
                END          
        ) AS rn

    FROM orders
) AS ranked_orders

WHERE rn = 1;

SELECT
    COUNT(*) AS total_records,
    COUNT(DISTINCT order_id) AS unique_order_ids
FROM orders_deduplicated;

-- Final Table


DROP TABLE IF EXISTS orders_clean;

CREATE TABLE o_clean AS

SELECT
    order_id,
    customer_id,
    store_id,
    rider_id,

    -- Standardize city names
    CASE
        WHEN LOWER(TRIM(city)) IN ('mumbai', 'bombay')
            THEN 'Mumbai'

        WHEN LOWER(TRIM(city)) IN
            ('bengaluru', 'bangalore', 'blr')
            THEN 'Bengaluru'

        WHEN LOWER(TRIM(city)) IN
            ('gurugram', 'gurgaon')
            THEN 'Gurugram'

        WHEN LOWER(TRIM(city)) IN
            ('hyderabad', 'hyd')
            THEN 'Hyderabad'

        ELSE TRIM(city)
    END AS city,

    -- Convert timestamps into IST
    CASE
        WHEN source_system = 'legacy_pos'
        THEN created_at::TIMESTAMPTZ
             AT TIME ZONE 'Asia/Kolkata'

        WHEN source_system = 'app'
        THEN created_at::TIMESTAMP
    END AS created_at_ist,

    source_system,
    status,
    gmv,
    discount,
    delivery_fee,
    promo_code,
    promised_minutes,
    delivered_minutes,

    -- Link refund to original order
    CASE
        WHEN status = 'REFUNDED'
        THEN REGEXP_REPLACE(order_id, '-R$', '')
        ELSE NULL
    END AS parent_order_id

FROM orders_deduplicated

WHERE LOWER(TRIM(is_test)) = 'false';

select * from o_clean;



DROP TABLE IF EXISTS store_night_costs;

CREATE TABLE store_night_costs AS

WITH night_dates AS (

    SELECT generate_series(
        DATE '2026-09-28',
        (
            SELECT MAX(created_at_ist)::date
            FROM o_clean
        ),
        INTERVAL '1 day'
    )::date AS night_date

),

night_order_counts AS (

    SELECT
        store_id,
        created_at_ist::date AS night_date,
        COUNT(*) AS night_orders

    FROM o_clean

    WHERE status = 'DELIVERED'
      AND created_at_ist >=
          TIMESTAMP '2026-09-28 00:00:00'

      AND EXTRACT(HOUR FROM created_at_ist)
          BETWEEN 0 AND 3

    GROUP BY
        store_id,
        created_at_ist::date

)

SELECT

    s.store_id,

    CASE
        WHEN LOWER(TRIM(s.city))
             IN ('mumbai', 'bombay')
            THEN 'Mumbai'

        WHEN LOWER(TRIM(s.city))
             IN ('bengaluru', 'bangalore', 'blr')
            THEN 'Bengaluru'

        WHEN LOWER(TRIM(s.city))
             IN ('gurugram', 'gurgaon')
            THEN 'Gurugram'

        WHEN LOWER(TRIM(s.city))
             IN ('hyderabad', 'hyd')
            THEN 'Hyderabad'

        ELSE TRIM(s.city)
    END AS city,

    nd.night_date,

    COALESCE(noc.night_orders, 0)
        AS night_orders,

    cp.night_store_cost_per_store_per_night
        AS store_night_cost,

    CASE
        WHEN COALESCE(noc.night_orders, 0) > 0
        THEN
            cp.night_store_cost_per_store_per_night
            / noc.night_orders

        ELSE NULL
    END AS allocated_cost_per_order

FROM stores s

CROSS JOIN night_dates nd

CROSS JOIN cost_parameters cp

LEFT JOIN night_order_counts noc
    ON s.store_id = noc.store_id
    AND nd.night_date = noc.night_date

WHERE LOWER(TRIM(s.night_enabled)) = 'true';

-- VERIFY
SELECT
    COUNT(*) AS total_store_nights,

    SUM(night_orders) AS total_night_orders,

    COUNT(*) FILTER (
        WHERE night_orders = 0
    ) AS zero_order_store_nights,

    SUM(store_night_cost) AS total_store_cost

FROM store_night_costs;

--Calculate contribution margin per order

DROP TABLE IF EXISTS order_unit_economics;

CREATE TABLE order_unit_economics AS

WITH refunds AS (

    SELECT
        parent_order_id,

        SUM(ABS(gmv)) AS refunded_gmv

    FROM o_clean

    WHERE status = 'REFUNDED'

    GROUP BY parent_order_id

)

SELECT

    o.order_id,
    o.customer_id,
    o.store_id,
    o.city,
    o.created_at_ist,

    EXTRACT(HOUR FROM o.created_at_ist)::INT
        AS order_hour,

    CASE
        WHEN EXTRACT(HOUR FROM o.created_at_ist)
             BETWEEN 0 AND 3
        THEN 'Night'

        ELSE 'Day'
    END AS hour_band,

    o.gmv,

    o.discount,

    COALESCE(r.refunded_gmv, 0)
        AS refunded_gmv,

    o.delivery_fee,

    -- Revenue from goods after discounts and refunds
    (
        (o.gmv - o.discount - COALESCE(r.refunded_gmv, 0))
        * cp.gross_margin_on_goods
    ) AS goods_revenue,

    -- Total net revenue
    (
        (
            o.gmv - o.discount - COALESCE(r.refunded_gmv, 0)
        ) * cp.gross_margin_on_goods
        + o.delivery_fee
    ) AS net_revenue,

    rc.rider_cost_per_order AS rider_cost,

    cp.packaging_cost_per_order AS packaging_cost

FROM o_clean o

LEFT JOIN refunds r
    ON o.order_id = r.parent_order_id

JOIN cost_rider_by_hour rc
    ON EXTRACT(HOUR FROM o.created_at_ist)::INT = rc.hour

CROSS JOIN cost_parameters cp

WHERE o.status = 'DELIVERED';

  AND o.created_at_ist >=
      TIMESTAMP '2026-09-28 00:00:00';

-- Contribution margin by city and hour band

WITH store_cost_by_city AS (

    SELECT
        city,
        SUM(store_night_cost) AS total_night_store_cost

    FROM store_night_costs

    GROUP BY city

),

margin_summary AS (

    SELECT

        o.city,
        o.hour_band,

        COUNT(*) AS total_orders,

        SUM(o.gmv) AS total_gmv,

        SUM(o.discount) AS total_discount,

        SUM(o.refunded_gmv) AS total_refunded_gmv,

        SUM(o.net_revenue) AS total_net_revenue,

        SUM(o.rider_cost) AS total_rider_cost,

        SUM(o.packaging_cost) AS total_packaging_cost,

        CASE
            WHEN o.hour_band = 'Night'
            THEN COALESCE(MAX(sc.total_night_store_cost), 0)

            ELSE 0
        END AS total_store_cost

    FROM order_unit_economics o

    LEFT JOIN store_cost_by_city sc
        ON o.city = sc.city

    GROUP BY
        o.city,
        o.hour_band

)

SELECT

    city,
    hour_band,
    total_orders,
    total_gmv,
    total_discount,
    total_refunded_gmv,
    total_net_revenue,
    total_rider_cost,
    total_packaging_cost,
    total_store_cost,

    (
        total_net_revenue
        - total_rider_cost
        - total_packaging_cost
        - total_store_cost
    ) AS total_contribution_margin,

    ROUND(

        (
            total_net_revenue
            - total_rider_cost
            - total_packaging_cost
            - total_store_cost
        ) / NULLIF(total_orders, 0),

        2

    ) AS contribution_margin_per_order

FROM margin_summary

ORDER BY
    city,
    hour_band;

ALTER TABLE order_unit_economics
ADD COLUMN cost_hour_band VARCHAR(30);

UPDATE order_unit_economics
SET cost_hour_band =
    CASE
        WHEN order_hour BETWEEN 0 AND 3
            THEN '00-03 Night'

        WHEN order_hour BETWEEN 4 AND 5
            THEN '04-05 Early Morning'

        WHEN order_hour BETWEEN 6 AND 21
            THEN '06-21 Day'

        WHEN order_hour BETWEEN 22 AND 23
            THEN '22-23 Late Night'
    END;

-- Overall Night vs Day contribution margin

WITH store_cost AS (

    SELECT
        SUM(store_night_cost) AS total_night_cost
    FROM store_night_costs

),

summary AS (

    SELECT
        hour_band,
        COUNT(*) AS total_orders,
        SUM(net_revenue) AS net_revenue,
        SUM(rider_cost) AS rider_cost,
        SUM(packaging_cost) AS packaging_cost

    FROM order_unit_economics

    GROUP BY hour_band

)

SELECT

    s.hour_band,
    s.total_orders,
    s.net_revenue,
    s.rider_cost,
    s.packaging_cost,

    CASE
        WHEN s.hour_band = 'Night'
        THEN sc.total_night_cost
        ELSE 0
    END AS night_store_cost,

    (
        s.net_revenue
        - s.rider_cost
        - s.packaging_cost
        - CASE
            WHEN s.hour_band = 'Night'
            THEN sc.total_night_cost
            ELSE 0
          END
    ) AS total_contribution_margin,

    ROUND(
        (
            s.net_revenue
            - s.rider_cost
            - s.packaging_cost
            - CASE
                WHEN s.hour_band = 'Night'
                THEN sc.total_night_cost
                ELSE 0
              END
        ) / NULLIF(s.total_orders, 0),
        2
    ) AS contribution_margin_per_order

FROM summary s
CROSS JOIN store_cost sc

ORDER BY s.hour_band;


-- Zippto Night Owl: the 12 business questions

-- 1. How many **delivered orders** are there after cleaning (all 16 weeks)?
      select count(*) from orders_deduplicated
	  where status = 'DELIVERED';
	  
-- 2. What is the **net GMV** (GMV minus refunds) by city since launch? Rank the cities.
      
WITH refunds AS (
    SELECT
        parent_order_id,
        SUM(ABS(gmv)) AS refunded_gmv
    FROM o_clean
    WHERE status = 'REFUNDED'
    GROUP BY parent_order_id
),
city_gmv AS (
    SELECT
        o.city,
        SUM(o.gmv) AS total_gmv,
        SUM(COALESCE(r.refunded_gmv, 0)) AS total_refunds,
        SUM(o.gmv - COALESCE(r.refunded_gmv, 0)) AS net_gmv
    FROM o_clean o
    LEFT JOIN refunds r
        ON o.order_id = r.parent_order_id
    WHERE o.status = 'DELIVERED'
      AND o.created_at_ist >= TIMESTAMP '2026-09-28 00:00:00'
    GROUP BY o.city
)
SELECT
    city,
    ROUND(total_gmv, 2) AS total_gmv,
    ROUND(total_refunds, 2) AS total_refunds,
    ROUND(net_gmv, 2) AS net_gmv,
    RANK() OVER (ORDER BY net_gmv DESC) AS city_rank
FROM city_gmv
ORDER BY city_rank;

-- 3. What **share of orders** since launch are night orders (%)?
      
SELECT
    COUNT(*) FILTER (
        WHERE EXTRACT(HOUR FROM created_at_ist) BETWEEN 0 AND 3
    ) AS night_orders,

    COUNT(*) AS total_orders,

    ROUND(
        100.0 * COUNT(*) FILTER (
            WHERE EXTRACT(HOUR FROM created_at_ist) BETWEEN 0 AND 3
        ) / NULLIF(COUNT(*), 0),
        2
    ) AS night_order_share_percentage

FROM o_clean
WHERE status = 'DELIVERED'
  AND created_at_ist >= TIMESTAMP '2026-09-28 00:00:00';

-- 4. What is the **average order value** (GMV) of night orders and of day orders since launch?
      
SELECT
    CASE
        WHEN EXTRACT(HOUR FROM created_at_ist) BETWEEN 0 AND 3
            THEN 'Night'
        ELSE 'Day'
    END AS order_period,

    COUNT(*) AS total_orders,

    ROUND(SUM(gmv), 2) AS total_gmv,

    ROUND(AVG(gmv), 2) AS average_order_value

FROM o_clean
WHERE status = 'DELIVERED'
  AND created_at_ist >= TIMESTAMP '2026-09-28 00:00:00'
GROUP BY order_period
ORDER BY order_period;

-- 5. What is the **on-time %** (delivered within the promised minutes) for night and for day orders since launch?
     
SELECT
    CASE
        WHEN EXTRACT(HOUR FROM created_at_ist) BETWEEN 0 AND 3
            THEN 'Night'
        ELSE 'Day'
    END AS order_period,

    COUNT(*) AS total_orders,

    COUNT(*) FILTER (
        WHERE delivered_minutes <= promised_minutes
    ) AS on_time_orders,

    ROUND(
        100.0 * COUNT(*) FILTER (
            WHERE delivered_minutes <= promised_minutes
        ) / NULLIF(COUNT(*), 0),
        2
    ) AS on_time_percentage

FROM o_clean
WHERE status = 'DELIVERED'
  AND created_at_ist >= TIMESTAMP '2026-09-28 00:00:00'
GROUP BY order_period
ORDER BY order_period;

-- 6. What is the **contribution margin per order** for night and for day orders since launch (net revenue after discounts, minus rider cost, packaging and night store cost, including store-nights with no orders)?
     
WITH order_summary AS (
    SELECT
        hour_band,
        COUNT(*) AS total_orders,
        SUM(net_revenue) AS total_net_revenue,
        SUM(rider_cost) AS total_rider_cost,
        SUM(packaging_cost) AS total_packaging_cost
    FROM order_unit_economics
    GROUP BY hour_band
),
store_summary AS (
    SELECT
        SUM(store_night_cost) AS total_night_store_cost
    FROM store_night_costs
)
SELECT
    o.hour_band,
    o.total_orders,
    ROUND(o.total_net_revenue, 2) AS net_revenue,
    ROUND(o.total_rider_cost, 2) AS rider_cost,
    ROUND(o.total_packaging_cost, 2) AS packaging_cost,

    ROUND(
        CASE
            WHEN o.hour_band = 'Night'
                THEN s.total_night_store_cost
            ELSE 0
        END, 2
    ) AS night_store_cost,

    ROUND(
        o.total_net_revenue
        - o.total_rider_cost
        - o.total_packaging_cost
        - CASE
            WHEN o.hour_band = 'Night'
                THEN s.total_night_store_cost
            ELSE 0
          END,
        2
    ) AS total_contribution_margin,

    ROUND(
        (
            o.total_net_revenue
            - o.total_rider_cost
            - o.total_packaging_cost
            - CASE
                WHEN o.hour_band = 'Night'
                    THEN s.total_night_store_cost
                ELSE 0
              END
        ) / NULLIF(o.total_orders, 0),
        2
    ) AS contribution_margin_per_order

FROM order_summary o
CROSS JOIN store_summary s
ORDER BY o.hour_band;

-- 7. Which **city** has the most negative contribution margin per night order?
   
WITH night_orders AS (
    SELECT
        city,
        COUNT(*) AS total_night_orders,
        SUM(net_revenue) AS total_net_revenue,
        SUM(rider_cost) AS total_rider_cost,
        SUM(packaging_cost) AS total_packaging_cost
    FROM order_unit_economics
    WHERE hour_band = 'Night'
    GROUP BY city
),
city_store_cost AS (
    SELECT
        city,
        SUM(store_night_cost) AS total_store_cost
    FROM store_night_costs
    GROUP BY city
)
SELECT
    n.city,
    n.total_night_orders,
    ROUND(n.total_net_revenue, 2) AS net_revenue,
    ROUND(n.total_rider_cost, 2) AS rider_cost,
    ROUND(n.total_packaging_cost, 2) AS packaging_cost,
    ROUND(COALESCE(s.total_store_cost, 0), 2) AS store_cost,

    ROUND(
        (
            n.total_net_revenue
            - n.total_rider_cost
            - n.total_packaging_cost
            - COALESCE(s.total_store_cost, 0)
        ) / NULLIF(n.total_night_orders, 0),
        2
    ) AS contribution_margin_per_order

FROM night_orders n
LEFT JOIN city_store_cost s
    ON n.city = s.city
ORDER BY contribution_margin_per_order ASC
LIMIT 1;

-- 8. What is the **night repeat rate**: of customers with at least one night order since launch, what % placed 2 or more?
    
WITH customer_night_orders AS (
    SELECT
        customer_id,
        COUNT(*) AS night_order_count
    FROM o_clean
    WHERE status = 'DELIVERED'
      AND created_at_ist >= TIMESTAMP '2026-09-28 00:00:00'
      AND EXTRACT(HOUR FROM created_at_ist) BETWEEN 0 AND 3
    GROUP BY customer_id
)
SELECT
    COUNT(*) AS customers_with_night_orders,

    COUNT(*) FILTER (
        WHERE night_order_count >= 2
    ) AS repeat_night_customers,

    ROUND(
        100.0 * COUNT(*) FILTER (
            WHERE night_order_count >= 2
        ) / NULLIF(COUNT(*), 0),
        2
    ) AS night_repeat_rate_percentage

FROM customer_night_orders;

-- 9. What is the **refund rate** (refunded GMV as % of GMV) for night and for day orders since launch?
      
WITH refunds AS (
    SELECT
        parent_order_id,
        SUM(ABS(gmv)) AS refunded_gmv
    FROM o_clean
    WHERE status = 'REFUNDED'
    GROUP BY parent_order_id
),
order_refunds AS (
    SELECT
        o.order_id,
        o.gmv,
        COALESCE(r.refunded_gmv, 0) AS refunded_gmv,

        CASE
            WHEN EXTRACT(HOUR FROM o.created_at_ist) BETWEEN 0 AND 3
                THEN 'Night'
            ELSE 'Day'
        END AS order_period

    FROM o_clean o
    LEFT JOIN refunds r
        ON o.order_id = r.parent_order_id

    WHERE o.status = 'DELIVERED'
      AND o.created_at_ist >= TIMESTAMP '2026-09-28 00:00:00'
)
SELECT
    order_period,
    ROUND(SUM(gmv), 2) AS total_gmv,
    ROUND(SUM(refunded_gmv), 2) AS refunded_gmv,

    ROUND(
        100.0 * SUM(refunded_gmv) / NULLIF(SUM(gmv), 0),
        2
    ) AS refund_rate_percentage

FROM order_refunds
GROUP BY order_period
ORDER BY order_period;

-- 10. How many **duplicate order rows** did you remove?
      
SELECT
    COUNT(*) AS total_rows,
    COUNT(DISTINCT order_id) AS unique_order_ids,
    COUNT(*) - COUNT(DISTINCT order_id) AS duplicate_rows_removed
FROM orders;

-- 11. How many **raw rows** have timestamps stamped in UTC?
  
SELECT
    COUNT(*) AS total_rows,

    COUNT(*) FILTER (
        WHERE TRIM(created_at) LIKE '%Z'
    ) AS utc_timestamp_rows

FROM orders;

-- 12. Experiment: how many **night orders per assigned user** did the free-delivery group and the control group place since launch, and what is the % lift?
     
WITH group_stats AS (
    SELECT
        a.experiment_group,

        COUNT(DISTINCT a.customer_id) AS assigned_users,

        COUNT(o.order_id) AS night_orders

    FROM experiment_assignment a

    LEFT JOIN o_clean o
        ON a.customer_id = o.customer_id
        AND o.status = 'DELIVERED'
        AND o.created_at_ist >= TIMESTAMP '2026-09-28 00:00:00'
        AND EXTRACT(HOUR FROM o.created_at_ist) BETWEEN 0 AND 3

    GROUP BY a.experiment_group
),
group_rates AS (
    SELECT
        experiment_group,
        assigned_users,
        night_orders,

        ROUND(
            night_orders::NUMERIC / NULLIF(assigned_users, 0),
            4
        ) AS night_orders_per_user

    FROM group_stats
),
comparison AS (
    SELECT
        MAX(night_orders_per_user) FILTER (
            WHERE LOWER(TRIM(experiment_group)) = 'free_delivery'
        ) AS free_delivery_rate,

        MAX(night_orders_per_user) FILTER (
            WHERE LOWER(TRIM(experiment_group)) = 'control'
        ) AS control_rate

    FROM group_rates
)
SELECT
    g.experiment_group,
    g.assigned_users,
    g.night_orders,
    g.night_orders_per_user,

    ROUND(
        100.0 * (c.free_delivery_rate - c.control_rate)
        / NULLIF(c.control_rate, 0),
        2
    ) AS percentage_lift

FROM group_rates g
CROSS JOIN comparison c
ORDER BY g.experiment_group;


-- Compare the number of assigned customers

SELECT
    experiment_group,
    COUNT(DISTINCT customer_id) AS assigned_users
FROM experiment_assignment
GROUP BY experiment_group
ORDER BY experiment_group;

-- Compare customer distribution by city

SELECT
    a.experiment_group,
    c.city,
    COUNT(DISTINCT a.customer_id) AS total_customers
FROM experiment_assignment a
INNER JOIN customers c
    ON a.customer_id = c.customer_id
GROUP BY
    a.experiment_group,
    c.city
ORDER BY
    a.experiment_group,
    c.city;
-- Compare average customer signup dates

SELECT
    a.experiment_group,
    ROUND(
        AVG(c.signup_date - a.assigned_at),
        2
    ) AS avg_days_between_signup_and_assignment
FROM experiment_assignment a
JOIN customers c
    ON a.customer_id = c.customer_id
GROUP BY a.experiment_group;

-- Compare conversion rates

WITH user_activity AS (
    SELECT
        a.customer_id,
        a.experiment_group,

        COUNT(o.order_id) AS delivered_orders

    FROM experiment_assignment a

    LEFT JOIN o_clean o
        ON a.customer_id = o.customer_id
        AND o.status = 'DELIVERED'
        AND o.created_at_ist >= TIMESTAMP '2026-09-28 00:00:00'

    GROUP BY
        a.customer_id,
        a.experiment_group
)
SELECT
    experiment_group,

    COUNT(*) AS assigned_users,

    COUNT(*) FILTER (
        WHERE delivered_orders > 0
    ) AS converted_users,

    ROUND(
        100.0 * COUNT(*) FILTER (
            WHERE delivered_orders > 0
        ) / NULLIF(COUNT(*), 0),
        2
    ) AS conversion_rate_percentage

FROM user_activity
GROUP BY experiment_group
ORDER BY experiment_group;

-- Compare order frequency


WITH user_night_orders AS (
    SELECT
        a.customer_id,
        a.experiment_group,
        COUNT(o.order_id) AS night_orders

    FROM experiment_assignment a

    LEFT JOIN orders_clean o
        ON a.customer_id = o.customer_id
        AND o.status = 'DELIVERED'
        AND o.created_at_ist >= TIMESTAMP '2026-09-28 00:00:00'
        AND EXTRACT(HOUR FROM o.created_at_ist) BETWEEN 0 AND 3

    GROUP BY
        a.customer_id,
        a.experiment_group
)
SELECT
    experiment_group,

    COUNT(*) AS assigned_users,

    SUM(night_orders) AS total_night_orders,

    ROUND(
        AVG(night_orders::NUMERIC),
        4
    ) AS night_orders_per_assigned_user,

    ROUND(
        AVG(night_orders::NUMERIC)
            FILTER (WHERE night_orders > 0),
        4
    ) AS night_orders_per_converted_user

FROM user_night_orders
GROUP BY experiment_group
ORDER BY experiment_group;


-- Compare average order value (AOV)


SELECT
    a.experiment_group,

    COUNT(o.order_id) AS total_delivered_orders,

    ROUND(SUM(o.gmv), 2) AS total_gmv,

    ROUND(AVG(o.gmv), 2) AS average_order_value

FROM experiment_assignment a

JOIN o_clean o
    ON a.customer_id = o.customer_id

WHERE o.status = 'DELIVERED'
  AND o.created_at_ist >= TIMESTAMP '2026-09-28 00:00:00'

GROUP BY a.experiment_group
ORDER BY a.experiment_group;
