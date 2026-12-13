-- ─────────────────────────────────────────────────────────────────────────────
-- Migration 015: Adding stock is never blocked
-- Run once in the Supabase SQL Editor (after 014). Safe to re-run.
--
-- Before: warehouse_single_entry refused ANY entry that left stock below zero,
--         including an 'add'. Since 007, consignments can push an item into
--         minus, so an item at -282 could not receive 165 units from a PO
--         ("Insufficient stock. Have: -282, Need: 165").
-- Now:    'add' always goes through (it only moves stock up). 'remove' is
--         still refused when it would take stock below zero, and 'adjustment'
--         still can't set a negative count.
-- ─────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION warehouse_single_entry(
  p_product_id  int,
  p_type        text,
  p_quantity    int,
  p_source      text    DEFAULT NULL,
  p_destination text    DEFAULT NULL,
  p_remarks     text    DEFAULT NULL,
  p_entry_date  text    DEFAULT NULL,
  p_image_urls  text[]  DEFAULT '{}'
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  prod       RECORD;
  entry      RECORD;
  next_stock int;
  ts         timestamptz := _warehouse_build_ts(p_entry_date);
BEGIN
  SELECT id, stock INTO prod FROM warehouse_products WHERE id = p_product_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product not found.'; END IF;

  next_stock := prod.stock;
  IF p_type = 'add'        THEN next_stock := next_stock + p_quantity;
  ELSIF p_type = 'remove'  THEN next_stock := next_stock - p_quantity;
  ELSIF p_type = 'adjustment' THEN next_stock := p_quantity;
  END IF;

  -- Only a removal (or a negative recount) is refused; adding always helps.
  IF p_type <> 'add' AND next_stock < 0 THEN
    RAISE EXCEPTION 'Insufficient stock. Have: %, Need: %', prod.stock, p_quantity;
  END IF;

  UPDATE warehouse_products SET stock = next_stock WHERE id = prod.id;

  INSERT INTO warehouse_entries(product_id, type, quantity, source, destination, remarks, images, created_at)
  VALUES (prod.id, p_type, p_quantity, p_source, p_destination, p_remarks, p_image_urls, ts)
  RETURNING * INTO entry;

  RETURN to_jsonb(entry);
END;
$$;

GRANT EXECUTE ON FUNCTION warehouse_single_entry(int,text,int,text,text,text,text,text[]) TO anon, authenticated, service_role;
