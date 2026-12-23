-- ─────────────────────────────────────────────────────────────────────────────
-- Migration 016: Stock may go below zero everywhere
-- Run once in the Supabase SQL Editor (after 015 and client/sql/005).
-- Safe to re-run. Changes no existing stock numbers.
--
-- Before: 007 let consignments push stock into minus and 015 let additions
--         through, but every other path still refused ("Accepting would make
--         stock negative (-45)", "Insufficient stock", "Stock must be 0 or
--         more"), and deleting an 'add' entry clamped stock at 0, silently
--         inventing units.
-- Now:    no path refuses or clamps a negative result. A minus number means
--         "more went out than the system knew about"; the next count fixes it.
--
-- Existing grants are kept (CREATE OR REPLACE).
-- ─────────────────────────────────────────────────────────────────────────────

BEGIN;

-- A recount ('adjustment') stores the new stock as its quantity, so it must be
-- allowed below zero. add / remove / shipment quantities stay >= 0: a negative
-- one would reverse the movement's direction.
ALTER TABLE warehouse_entries DROP CONSTRAINT IF EXISTS warehouse_entries_quantity_check;
ALTER TABLE warehouse_entries
  ADD CONSTRAINT warehouse_entries_quantity_check CHECK (type = 'adjustment' OR quantity >= 0);

-- Accept a sheet count
CREATE OR REPLACE FUNCTION warehouse_resolve_sheet_diff(p_product_id BIGINT, p_action TEXT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  cur_status TEXT;
  rec        RECORD;
  target     INTEGER;
BEGIN
  IF p_action NOT IN ('accept', 'ignore') THEN
    RAISE EXCEPTION 'Unknown action %', p_action;
  END IF;

  SELECT sheet_status INTO cur_status FROM warehouse_products WHERE id = p_product_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Item not found.'; END IF;
  IF cur_status IS DISTINCT FROM 'open' THEN
    RETURN jsonb_build_object('product_id', p_product_id, 'action', 'none', 'status', cur_status);
  END IF;

  SELECT * INTO rec FROM warehouse_sheet_reconciliation() r WHERE r.product_id = p_product_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'No sheet count recorded for this item.'; END IF;

  IF p_action = 'accept' AND rec.diff <> 0 THEN
    target := rec.stock + rec.diff;
    -- The reconciliation recognises this recount by its "Warehouse sheet count"
    -- prefix. Keep it.
    PERFORM warehouse_set_stock(
      p_product_id, target,
      'Warehouse sheet count (' || COALESCE(rec.sheet_count_label, rec.sheet_count_date::text) || ')'
        || CASE WHEN rec.moved_since <> 0
                THEN ' + ' || rec.moved_since || ' moved since' ELSE '' END);
  END IF;

  UPDATE warehouse_products
  SET sheet_status = CASE WHEN p_action = 'accept' THEN 'accepted' ELSE 'ignored' END
  WHERE id = p_product_id;

  RETURN jsonb_build_object('product_id', p_product_id, 'action', p_action,
                            'diff', rec.diff, 'new_stock', COALESCE(target, rec.stock));
END;
$$;

-- Admin → Products stock edit
CREATE OR REPLACE FUNCTION warehouse_set_stock(
  p_product_id BIGINT,
  p_new_stock  INTEGER,
  p_remarks    TEXT DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  cur_stock INTEGER;
  entry     RECORD;
BEGIN
  IF p_new_stock IS NULL THEN
    RAISE EXCEPTION 'Enter a stock number.';
  END IF;

  SELECT stock INTO cur_stock FROM warehouse_products WHERE id = p_product_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Item not found.'; END IF;

  IF cur_stock = p_new_stock THEN
    RETURN jsonb_build_object('changed', false);
  END IF;

  UPDATE warehouse_products SET stock = p_new_stock WHERE id = p_product_id;

  INSERT INTO warehouse_entries
    (product_id, type, quantity, remarks, images, created_at, stock_before, stock_after)
  VALUES
    (p_product_id, 'adjustment', p_new_stock,
     COALESCE(NULLIF(p_remarks, ''), 'Admin stock edit'),
     '{}', now(), cur_stock, p_new_stock)
  RETURNING * INTO entry;

  RETURN jsonb_build_object('changed', true, 'entry', to_jsonb(entry));
END;
$$;

-- Stock Entry: add / remove / recount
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

  UPDATE warehouse_products SET stock = next_stock WHERE id = prod.id;

  INSERT INTO warehouse_entries(product_id, type, quantity, source, destination, remarks, images, created_at)
  VALUES (prod.id, p_type, p_quantity, p_source, p_destination, p_remarks, p_image_urls, ts)
  RETURNING * INTO entry;

  RETURN to_jsonb(entry);
END;
$$;

-- Bulk remove by product id (was only in the live database until now)
CREATE OR REPLACE FUNCTION bulk_remove_by_id(
  p_deductions  jsonb,
  p_destination text,
  p_remarks     text   DEFAULT NULL,
  p_entry_date  text   DEFAULT NULL,
  p_image_urls  text[] DEFAULT '{}'
) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  item jsonb; prod_id bigint; qty int;
  ts timestamptz; first_row bool := true;
  v_before int; v_after int;
BEGIN
  ts := CASE WHEN p_entry_date IS NOT NULL
             THEN (p_entry_date || ' ' || to_char(NOW(), 'HH24:MI:SS'))::timestamptz
             ELSE NOW() END;
  FOR item IN SELECT * FROM jsonb_array_elements(p_deductions) LOOP
    prod_id := (item->>'product_id')::bigint; qty := (item->>'quantity')::int;
    SELECT stock INTO v_before FROM warehouse_products WHERE id = prod_id FOR UPDATE;
    IF v_before IS NULL THEN RAISE EXCEPTION 'Product id % not found.', prod_id; END IF;
    v_after := v_before - qty;
    UPDATE warehouse_products SET stock = v_after WHERE id = prod_id;
    INSERT INTO warehouse_entries(product_id, type, quantity, destination, remarks, images, created_at, stock_before, stock_after)
    VALUES (prod_id, 'remove', qty, p_destination, p_remarks,
            CASE WHEN first_row THEN p_image_urls ELSE '{}' END, ts, v_before, v_after);
    first_row := false;
  END LOOP;
END;
$$;

-- Bulk remove by name
CREATE OR REPLACE FUNCTION warehouse_bulk_remove(
  p_deductions  jsonb,
  p_destination text,
  p_remarks     text    DEFAULT NULL,
  p_entry_date  text    DEFAULT NULL,
  p_image_urls  text[]  DEFAULT '{}'
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  i                  int := 0;
  item               jsonb;
  prod               RECORD;
  entry              RECORD;
  ts                 timestamptz := _warehouse_build_ts(p_entry_date);
  results            jsonb := '[]'::jsonb;
  all_names          text[];
  product_key        text := NULL;
  ref_qty            int;
  corrugation_needed int := 0;
  needs_blue_box     bool := false;
  needs_ribbon       bool := false;

  CORRUGATION_ELE     constant int := 200;
  CORRUGATION_KIKO    constant int := 115;
  CORRUGATION_CLOTH   constant int := 28;
  CORRUGATION_NEWBORN constant int := 28;
BEGIN
  -- Collect lowercased item names
  SELECT array_agg(LOWER(p_deductions->j->>'name'))
  INTO all_names
  FROM generate_series(0, jsonb_array_length(p_deductions) - 1) AS j;

  -- Detect product family
  IF all_names && ARRAY['sage green teether','aqua blue teether','baby pink teether',
                         'oat beige teether','slate grey teether','ele box','ele thank you card'] THEN
    product_key := 'ele';
  ELSIF all_names && ARRAY['sage green kiko teether','cloud white kiko teether','kiko box'] THEN
    product_key := 'kiko';
  ELSIF all_names && ARRAY['my first patterns book','my first faces book','my first puzzles book','book kit sleeve'] THEN
    product_key := 'cloth';
  ELSIF all_names && ARRAY['flashcards','gift kit sleeve','gift kit thank you card'] THEN
    product_key := 'newborn';
  END IF;

  -- Reference quantity (min excluding flashcards)
  SELECT MIN((p_deductions->j->>'quantity')::int)
  INTO ref_qty
  FROM generate_series(0, jsonb_array_length(p_deductions) - 1) AS j
  WHERE LOWER(p_deductions->j->>'name') <> 'flashcards';

  IF ref_qty IS NULL THEN
    SELECT MIN((p_deductions->j->>'quantity')::int)
    INTO ref_qty
    FROM generate_series(0, jsonb_array_length(p_deductions) - 1) AS j;
  END IF;

  -- Calculate auto-deduction amounts
  corrugation_needed := CASE product_key
    WHEN 'ele'     THEN CEIL(ref_qty::numeric / CORRUGATION_ELE)::int
    WHEN 'kiko'    THEN CEIL(ref_qty::numeric / CORRUGATION_KIKO)::int
    WHEN 'cloth'   THEN CEIL(ref_qty::numeric / CORRUGATION_CLOTH)::int
    WHEN 'newborn' THEN CEIL(ref_qty::numeric / CORRUGATION_NEWBORN)::int
    ELSE 0
  END;
  needs_blue_box := product_key IN ('cloth', 'newborn');
  needs_ribbon   := product_key = 'newborn';

  -- ── Check auto-deducted items exist (stock may go below zero) ────────────
  IF corrugation_needed > 0 THEN
    SELECT id, stock INTO prod FROM warehouse_products WHERE LOWER(name) = 'corrugation box';
    IF NOT FOUND THEN RAISE EXCEPTION '"Corrugation Box" not found in inventory.'; END IF;
  END IF;

  IF needs_blue_box THEN
    SELECT id, stock INTO prod FROM warehouse_products WHERE LOWER(name) = 'blue box';
    IF NOT FOUND THEN RAISE EXCEPTION '"Blue Box" not found in inventory.'; END IF;
  END IF;

  IF needs_ribbon THEN
    SELECT id, stock INTO prod FROM warehouse_products WHERE LOWER(name) = 'ribbon';
    IF NOT FOUND THEN RAISE EXCEPTION '"Ribbon" not found in inventory.'; END IF;
  END IF;

  -- ── Deduct main items ────────────────────────────────────────────────────
  FOR i IN 0 .. jsonb_array_length(p_deductions) - 1
  LOOP
    item := p_deductions -> i;

    SELECT id, stock INTO prod
    FROM warehouse_products
    WHERE LOWER(name) = LOWER(item->>'name')
    FOR UPDATE;

    IF NOT FOUND THEN RAISE EXCEPTION 'Item not found: %', item->>'name'; END IF;

    UPDATE warehouse_products SET stock = stock - (item->>'quantity')::int WHERE id = prod.id;

    INSERT INTO warehouse_entries(product_id, type, quantity, destination, remarks, images, created_at)
    VALUES (prod.id, 'remove', (item->>'quantity')::int, p_destination, p_remarks,
            CASE WHEN i = 0 THEN p_image_urls ELSE '{}' END, ts)
    RETURNING * INTO entry;

    results := results || to_jsonb(entry);
  END LOOP;

  -- ── Auto-deduct Corrugation Box ──────────────────────────────────────────
  IF corrugation_needed > 0 THEN
    SELECT id, stock INTO prod FROM warehouse_products WHERE LOWER(name) = 'corrugation box' FOR UPDATE;
    UPDATE warehouse_products SET stock = stock - corrugation_needed WHERE id = prod.id;
    INSERT INTO warehouse_entries(product_id, type, quantity, destination, remarks, images, created_at)
    VALUES (prod.id, 'remove', corrugation_needed, p_destination,
            'Auto: corrugation for ' || COALESCE(product_key,''), '{}', ts)
    RETURNING * INTO entry;
    results := results || to_jsonb(entry);
  END IF;

  -- ── Auto-deduct Blue Box ─────────────────────────────────────────────────
  IF needs_blue_box THEN
    SELECT id, stock INTO prod FROM warehouse_products WHERE LOWER(name) = 'blue box' FOR UPDATE;
    UPDATE warehouse_products SET stock = stock - ref_qty WHERE id = prod.id;
    INSERT INTO warehouse_entries(product_id, type, quantity, destination, remarks, images, created_at)
    VALUES (prod.id, 'remove', ref_qty, p_destination,
            'Auto: blue box for ' || COALESCE(product_key,''), '{}', ts)
    RETURNING * INTO entry;
    results := results || to_jsonb(entry);
  END IF;

  -- ── Auto-deduct Ribbon ───────────────────────────────────────────────────
  IF needs_ribbon THEN
    SELECT id, stock INTO prod FROM warehouse_products WHERE LOWER(name) = 'ribbon' FOR UPDATE;
    UPDATE warehouse_products SET stock = stock - ref_qty WHERE id = prod.id;
    INSERT INTO warehouse_entries(product_id, type, quantity, destination, remarks, images, created_at)
    VALUES (prod.id, 'remove', ref_qty, p_destination,
            'Auto: ' || ref_qty || 'm ribbon for newborn', '{}', ts)
    RETURNING * INTO entry;
    results := results || to_jsonb(entry);
  END IF;

  RETURN jsonb_build_object('entries', results);
END;
$$;

-- Delete a History entry: reverse it exactly
create or replace function warehouse_delete_entry(p_entry_id int)
returns void
language plpgsql security definer as $$
declare
  entry record;
begin
  select * into entry from warehouse_entries where id = p_entry_id;
  if not found then raise exception 'Entry not found.'; end if;

  if exists (select 1 from purchase_order_receipts where warehouse_entry_id = p_entry_id) then
    raise exception 'This entry is a purchase order delivery. Edit or delete it from Purchase Orders.';
  end if;

  if entry.type = 'add' then
    update warehouse_products set stock = stock - entry.quantity where id = entry.product_id;
  elsif entry.type = 'remove' then
    update warehouse_products set stock = stock + entry.quantity where id = entry.product_id;
  -- adjustment: cannot reliably reverse, leave stock unchanged
  end if;

  delete from warehouse_entries where id = p_entry_id;
end $$;

-- Reports: items in minus count as out of stock, with 0 days left
CREATE OR REPLACE FUNCTION warehouse_report_stats(
  p_from      text  DEFAULT NULL,
  p_to        text  DEFAULT NULL,
  p_item_type text  DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  from_date  date := COALESCE(p_from::date, CURRENT_DATE - 30);
  to_date    date := COALESCE(p_to::date, CURRENT_DATE);
  days_count int  := GREATEST(1, (to_date - from_date)::int);
  summary    RECORD;
  trend      jsonb;
  top_items  jsonb;
BEGIN
  -- Summary cards
  SELECT
    COALESCE(SUM(stock), 0)                                                    AS total_stock,
    COUNT(*) FILTER (WHERE stock <= 0)                                         AS out_of_stock,
    COUNT(*) FILTER (WHERE stock > 0 AND stock <= low_stock_threshold)         AS low_stock
  INTO summary
  FROM warehouse_products
  WHERE (p_item_type IS NULL OR item_type = p_item_type);

  -- Daily trend
  SELECT jsonb_agg(
    jsonb_build_object('date', t.day, 'added', t.added, 'removed', t.removed)
    ORDER BY t.day
  ) INTO trend
  FROM (
    SELECT
      DATE(ie.created_at)                                                             AS day,
      SUM(CASE WHEN ie.type = 'add'    THEN ie.quantity ELSE 0 END)                  AS added,
      SUM(CASE WHEN ie.type = 'remove' THEN ie.quantity ELSE 0 END)                  AS removed
    FROM warehouse_entries ie
    JOIN warehouse_products p ON p.id = ie.product_id
    WHERE DATE(ie.created_at) BETWEEN from_date AND to_date
      AND (p_item_type IS NULL OR p.item_type = p_item_type)
    GROUP BY DATE(ie.created_at)
  ) t;

  -- Top items with days-remaining forecast
  SELECT jsonb_agg(
    jsonb_build_object(
      'name',            t.name,
      'item_type',       t.item_type,
      'current_stock',   t.current_stock,
      'total_added',     t.total_added,
      'total_removed',   t.total_removed,
      'avg_daily_usage', ROUND(t.total_removed::numeric / days_count, 2),
      'days_remaining',  CASE WHEN t.total_removed > 0
                           THEN GREATEST(0, FLOOR(t.current_stock::numeric * days_count / t.total_removed)::int)
                           ELSE NULL END
    )
    ORDER BY t.total_removed DESC NULLS LAST
  ) INTO top_items
  FROM (
    SELECT
      p.name, p.item_type, p.stock AS current_stock,
      COALESCE(SUM(CASE WHEN ie.type = 'add'    THEN ie.quantity ELSE 0 END), 0) AS total_added,
      COALESCE(SUM(CASE WHEN ie.type = 'remove' THEN ie.quantity ELSE 0 END), 0) AS total_removed
    FROM warehouse_products p
    LEFT JOIN warehouse_entries ie ON ie.product_id = p.id
      AND DATE(ie.created_at) BETWEEN from_date AND to_date
      AND (p_item_type IS NULL OR p.item_type = p_item_type)
    WHERE (p_item_type IS NULL OR p.item_type = p_item_type)
    GROUP BY p.id, p.name, p.item_type, p.stock
  ) t;

  RETURN jsonb_build_object(
    'summary',  jsonb_build_object(
                  'total_stock',  summary.total_stock,
                  'out_of_stock', summary.out_of_stock,
                  'low_stock',    summary.low_stock),
    'trend',    COALESCE(trend, '[]'::jsonb),
    'topItems', COALESCE(top_items, '[]'::jsonb),
    'period',   jsonb_build_object('from', from_date, 'to', to_date, 'days', days_count)
  );
END;
$$;

COMMIT;
