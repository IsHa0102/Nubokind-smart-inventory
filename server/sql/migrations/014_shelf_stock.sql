-- ─────────────────────────────────────────────────────────────────────────────
-- Migration 014: Shelf stock (what is physically in the warehouse today)
-- Run once in the Supabase SQL Editor (after 013). Safe to re-run.
--
-- Since 006, a confirmed consignment deducts its stock the moment it is
-- logged, whatever its dispatch date. So warehouse_products.stock means
-- "free to send", and it is lower than what sits on the shelf whenever a
-- consignment is booked for a later day.
--
-- shelf_stock = stock + what confirmed consignments with a dispatch date after
-- today still hold. Those goods have not left yet. Same rule the sheet
-- reconciliation uses (006 §4): a consignment entry counts as gone once its
-- dispatch date is reached. So on the day of a sheet count, shelf_stock equals
-- the reconciliation's system_at_count and can be compared with the sheet.
--
-- Tentative and cancelled consignments net to zero across their entries, so
-- they never add anything. Read-only: nothing here moves stock.
-- ─────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION warehouse_shelf_stock()
RETURNS TABLE (
  product_id  BIGINT,
  stock       INTEGER,
  held        INTEGER,
  shelf_stock INTEGER
)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  WITH held AS (
    SELECT e.product_id,
           -SUM(
             CASE
               WHEN e.stock_before IS NOT NULL AND e.stock_after IS NOT NULL
                 THEN e.stock_after - e.stock_before
               WHEN e.type = 'add'    THEN  e.quantity
               WHEN e.type = 'remove' THEN -e.quantity
               ELSE 0
             END)::INTEGER AS held
    FROM warehouse_entries e
    JOIN warehouse_planned_shipments s ON s.id = e.consignment_id
    WHERE s.dispatch_date > _warehouse_today()
    GROUP BY e.product_id
  )
  SELECT p.id,
         p.stock,
         COALESCE(h.held, 0),
         p.stock + COALESCE(h.held, 0)
  FROM warehouse_products p
  LEFT JOIN held h ON h.product_id = p.id
$$;

REVOKE EXECUTE ON FUNCTION warehouse_shelf_stock() FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION warehouse_shelf_stock() TO authenticated, service_role;
