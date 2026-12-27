-- ─────────────────────────────────────────────────────────────────────────────
-- Migration 017: Stock is anchored to the last accepted count; per-item ledger
-- Run once in the Supabase SQL Editor (after 016). Safe to re-run.
-- Changes no existing stock numbers.
--
-- Problem: the 24 Dec sheet count is accepted, then someone logs a consignment
-- that left on 22 Dec. The count already saw those goods gone, but logging it
-- deducted them a second time. The reconciliation could see the gap, but the
-- item was already 'accepted', so nothing showed it.
--
-- Rule from now on, for every item that has an accepted count:
--
--     stock = that count + everything that HAPPENED after it
--
-- When something is logged, edited, cancelled, deleted or re-dated and it
-- happened before the count, its entry is still written (History and usage
-- reports stay true) and a second entry linked to the count puts the stock
-- back: "Already counted: ...". This runs from triggers at commit, so every
-- write path is covered: consignments, PO deliveries, Stock Entry, deletes.
--
-- What is an accepted count ("anchor"):
--   * a sheet count someone accepted, or that already matched the system;
--   * a manual recount (Stock Entry → Recount, Admin stock edit).
-- "Keep system" is not one: the person said the sheet was wrong.
--
-- When did something happen ("moment"):
--   * its day: dispatch date for a consignment, entry date for the rest;
--   * logged on that same day → the exact time it was logged, so a delivery
--     logged in the afternoon is after a count synced that morning;
--   * logged on another day → the start of its day. A sheet count synced on a
--     later day → the end of its day. So an entry dated ON the count day but
--     logged later is treated as already counted (same rule as 006).
--
-- Don't change warehouse_products.stock with plain SQL: without an entry, the
-- next movement of that item would undo it. Use warehouse_set_stock().
-- ─────────────────────────────────────────────────────────────────────────────

BEGIN;

-- ═════════════════════════════════════════════════════════════════════════════
-- 1. Data: when an entry was logged, and every count ever synced
-- ═════════════════════════════════════════════════════════════════════════════
-- created_at is the day the movement is dated; it is back-dated on purpose.
-- recorded_at is when it was typed in, and is never edited.
ALTER TABLE warehouse_entries ADD COLUMN IF NOT EXISTS recorded_at TIMESTAMPTZ;

-- Old rows: ids follow logging order, so a back-dated row was logged no earlier
-- than the latest row before it (and never in the future).
UPDATE warehouse_entries e SET recorded_at = r.at
FROM (SELECT id, LEAST(MAX(created_at) OVER (ORDER BY id), now()) AS at FROM warehouse_entries) r
WHERE r.id = e.id AND e.recorded_at IS NULL;

ALTER TABLE warehouse_entries ALTER COLUMN recorded_at SET DEFAULT now();
ALTER TABLE warehouse_entries ALTER COLUMN recorded_at SET NOT NULL;

-- When the consignment's goods leave, set by trigger whenever dispatch_date
-- changes. NULL on rows from before this migration (see _warehouse_entry_moment);
-- not backfilled, because updating those rows would fire the dashboard webhook.
ALTER TABLE warehouse_planned_shipments ADD COLUMN IF NOT EXISTS stock_at TIMESTAMPTZ;

CREATE TABLE IF NOT EXISTS warehouse_stock_counts (
  id              BIGSERIAL PRIMARY KEY,
  product_id      BIGINT NOT NULL REFERENCES warehouse_products(id) ON DELETE CASCADE,
  source          TEXT NOT NULL CHECK (source IN ('sheet', 'manual')),
  counted         INTEGER NOT NULL,
  label           TEXT,
  count_date      DATE NOT NULL,
  recorded_at     TIMESTAMPTZ NOT NULL DEFAULT now(),   -- first synced / typed in
  count_at        TIMESTAMPTZ NOT NULL,                 -- its place in time
  -- open: not reviewed · matched: agreed with the system · applied: stock set
  -- to it · kept: system number kept · replaced: a newer sheet count came first
  status          TEXT NOT NULL CHECK (status IN ('open', 'matched', 'applied', 'kept', 'replaced')),
  system_at_count INTEGER,                              -- system stock at count_at, when resolved
  resolved_at     TIMESTAMPTZ,
  baseline        INTEGER,                              -- set = this count is an anchor
  anchored_at     TIMESTAMPTZ,
  CHECK ((baseline IS NULL) = (anchored_at IS NULL))
);
CREATE INDEX IF NOT EXISTS warehouse_stock_counts_product_idx ON warehouse_stock_counts(product_id, id DESC);
ALTER TABLE warehouse_stock_counts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON warehouse_stock_counts FROM anon, authenticated;
GRANT ALL ON warehouse_stock_counts TO service_role;
GRANT USAGE, SELECT ON SEQUENCE warehouse_stock_counts_id_seq TO service_role;

-- An 'adjustment' entry belongs to the count that caused it.
ALTER TABLE warehouse_entries
  ADD COLUMN IF NOT EXISTS count_id BIGINT REFERENCES warehouse_stock_counts(id) ON DELETE SET NULL;

-- ═════════════════════════════════════════════════════════════════════════════
-- 2. Time helpers
-- ═════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION _warehouse_day(p_ts TIMESTAMPTZ)
RETURNS DATE LANGUAGE sql STABLE AS $$ SELECT (p_ts AT TIME ZONE 'Asia/Kolkata')::date $$;

CREATE OR REPLACE FUNCTION _warehouse_moment(p_day DATE, p_recorded TIMESTAMPTZ, p_end_of_day BOOLEAN DEFAULT false)
RETURNS TIMESTAMPTZ LANGUAGE sql STABLE SET search_path = public AS $$
  SELECT CASE
    WHEN p_day = _warehouse_day(p_recorded) THEN p_recorded
    WHEN p_end_of_day THEN ((p_day + 1)::timestamp AT TIME ZONE 'Asia/Kolkata') - interval '1 microsecond'
    ELSE p_day::timestamp AT TIME ZONE 'Asia/Kolkata'
  END
$$;

CREATE OR REPLACE FUNCTION _warehouse_entry_moment(
  p_created TIMESTAMPTZ, p_recorded TIMESTAMPTZ,
  p_dispatch_date DATE, p_stock_at TIMESTAMPTZ, p_shipment_created TIMESTAMPTZ
) RETURNS TIMESTAMPTZ LANGUAGE sql STABLE SET search_path = public AS $$
  SELECT CASE
    WHEN p_dispatch_date IS NOT NULL
      THEN COALESCE(p_stock_at, _warehouse_moment(p_dispatch_date, p_shipment_created))
    -- A stock entry can't have happened after it was logged.
    ELSE _warehouse_moment(LEAST(_warehouse_day(p_created), _warehouse_day(p_recorded)), p_recorded)
  END
$$;

-- Net movement of an item that happened after p_at. Recounts and corrections
-- are not movements.
CREATE OR REPLACE FUNCTION _warehouse_moved_since(p_product_id BIGINT, p_at TIMESTAMPTZ)
RETURNS INTEGER LANGUAGE sql STABLE SET search_path = public AS $$
  SELECT COALESCE(SUM(CASE WHEN e.type = 'add' THEN e.quantity ELSE -e.quantity END), 0)::INTEGER
  FROM warehouse_entries e
  LEFT JOIN warehouse_planned_shipments s ON s.id = e.consignment_id
  WHERE e.product_id = p_product_id
    AND e.type IN ('add', 'remove')
    AND _warehouse_entry_moment(e.created_at, e.recorded_at, s.dispatch_date, s.stock_at, s.created_at) > p_at
$$;

-- ═════════════════════════════════════════════════════════════════════════════
-- 3. Backfill counts from past recounts (first run only)
-- ═════════════════════════════════════════════════════════════════════════════
DO $$
DECLARE
  e        RECORD;
  is_sheet BOOLEAN;
  v_label  TEXT;
  m        TEXT[];
  v_day    DATE;
  v_id     BIGINT;
BEGIN
  IF EXISTS (SELECT 1 FROM warehouse_stock_counts) THEN RETURN; END IF;

  FOR e IN SELECT * FROM warehouse_entries WHERE type = 'adjustment' AND count_id IS NULL ORDER BY id LOOP
    is_sheet := COALESCE(e.remarks, '') LIKE 'Warehouse sheet count%';
    v_label  := CASE WHEN is_sheet THEN substring(e.remarks FROM '\(([^)]*)\)') END;
    v_day    := LEAST(_warehouse_day(e.created_at), _warehouse_day(e.recorded_at));

    -- "22 Decmber" → that day, in the year that puts it on or before the recount.
    -- An impossible date ("31 November") falls back to the recount's own day.
    m := regexp_match(COALESCE(v_label, ''), '^\s*(\d{1,2})\s+([A-Za-z]{3})[A-Za-z]*\s*,?\s*(\d{4})?');
    IF m IS NOT NULL AND lower(m[2]) = ANY (ARRAY['jan','feb','mar','apr','may','jun','jul','aug','sep','oct','nov','dec']) THEN
      BEGIN
        v_day := to_date(m[1] || ' ' || m[2] || ' ' || COALESCE(m[3], extract(year FROM v_day)::int::text), 'DD Mon YYYY');
        IF v_day > _warehouse_day(e.recorded_at) THEN v_day := (v_day - interval '1 year')::date; END IF;
      EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN NULL;
      END;
    END IF;

    INSERT INTO warehouse_stock_counts
      (product_id, source, counted, label, count_date, recorded_at, count_at, status, resolved_at)
    VALUES
      (e.product_id, CASE WHEN is_sheet THEN 'sheet' ELSE 'manual' END,
       -- An accepted count stored "count + moves since"; the remark has the moves.
       e.quantity - CASE WHEN is_sheet
                         THEN COALESCE(substring(e.remarks FROM '\+ (-?\d+) moved since')::INTEGER, 0) ELSE 0 END,
       v_label, v_day, e.recorded_at, _warehouse_moment(v_day, e.recorded_at, true), 'applied', e.recorded_at)
    RETURNING id INTO v_id;
    UPDATE warehouse_entries SET count_id = v_id WHERE id = e.id;
  END LOOP;

  -- Newest recount of each item is its anchor. The baseline is worked out from
  -- today's stock, so nothing moves now. A sheet count that no longer adds up to
  -- today's stock was already hit by the double counting: anchoring it would lock
  -- the wrong number in, so it gets no anchor until its next count is accepted.
  UPDATE warehouse_stock_counts c
  SET baseline = p.stock - _warehouse_moved_since(p.id, c.count_at), anchored_at = c.recorded_at
  FROM warehouse_products p
  WHERE p.id = c.product_id
    AND c.id = (SELECT MAX(x.id) FROM warehouse_stock_counts x WHERE x.product_id = p.id)
    AND (c.source = 'manual' OR c.counted = p.stock - _warehouse_moved_since(p.id, c.count_at));

  -- The sheet count on screen now, if it isn't one of the recounts above.
  INSERT INTO warehouse_stock_counts
    (product_id, source, counted, label, count_date, recorded_at, count_at, status)
  SELECT p.id, 'sheet', p.sheet_stock, p.sheet_count_label, d.day, p.sheet_synced_at,
         _warehouse_moment(d.day, p.sheet_synced_at, true),
         CASE p.sheet_status WHEN 'accepted' THEN 'applied' WHEN 'ignored' THEN 'kept' ELSE 'open' END
  FROM warehouse_products p
  CROSS JOIN LATERAL (
    SELECT LEAST(COALESCE(p.sheet_count_date, _warehouse_day(p.sheet_synced_at)),
                 _warehouse_day(p.sheet_synced_at)) AS day) d
  WHERE p.sheet_stock IS NOT NULL AND p.sheet_synced_at IS NOT NULL
    AND NOT EXISTS (SELECT 1 FROM warehouse_stock_counts c
                    WHERE c.product_id = p.id AND c.source = 'sheet'
                      AND c.count_date = d.day AND c.counted = p.sheet_stock);

  -- An accepted count still on screen that doesn't add up: put it back up for
  -- review instead of showing "Synced".
  WITH reopened AS (
    UPDATE warehouse_stock_counts c SET status = 'open', resolved_at = NULL
    FROM warehouse_products p
    WHERE p.id = c.product_id AND p.sheet_status = 'accepted'
      AND c.source = 'sheet' AND c.baseline IS NULL AND c.counted = p.sheet_stock
      AND c.id = (SELECT MAX(x.id) FROM warehouse_stock_counts x WHERE x.product_id = p.id)
      AND c.counted <> p.stock - _warehouse_moved_since(p.id, c.count_at)
    RETURNING c.product_id
  )
  UPDATE warehouse_products SET sheet_status = 'open' WHERE id IN (SELECT product_id FROM reopened);
END $$;

-- ═════════════════════════════════════════════════════════════════════════════
-- 4. Keep stock = anchor + what happened after it
-- ═════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION _warehouse_settle_to_count(
  p_product_id BIGINT, p_consignment_id BIGINT DEFAULT NULL, p_what TEXT DEFAULT NULL
) RETURNS INTEGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  cur_stock INTEGER;
  c         RECORD;
  s         RECORD;
  drift     INTEGER;
  what      TEXT := COALESCE('Consignment #' || p_consignment_id, p_what, 'A change');
  count_nm  TEXT;
  remark    TEXT;
BEGIN
  SELECT stock INTO cur_stock FROM warehouse_products WHERE id = p_product_id FOR UPDATE;
  IF NOT FOUND THEN RETURN 0; END IF;   -- item deleted in this transaction

  SELECT * INTO c FROM warehouse_stock_counts
  WHERE product_id = p_product_id AND baseline IS NOT NULL
  ORDER BY anchored_at DESC, id DESC LIMIT 1;
  IF NOT FOUND THEN RETURN 0; END IF;

  drift := cur_stock - (c.baseline + _warehouse_moved_since(p_product_id, c.count_at));
  IF drift = 0 THEN RETURN 0; END IF;

  count_nm := CASE WHEN c.source = 'sheet'
                   THEN COALESCE(c.label, to_char(c.count_date, 'FMDD Mon')) || ' sheet count'
                   ELSE to_char(c.count_date, 'FMDD Mon') || ' recount' END;
  remark := what || ' changed: stock matched to the ' || count_nm || ' again';
  IF p_consignment_id IS NOT NULL THEN
    SELECT dispatch_date, COALESCE(stock_at, _warehouse_moment(dispatch_date, created_at)) AS at
    INTO s FROM warehouse_planned_shipments WHERE id = p_consignment_id;
    IF s.at <= c.count_at THEN
      remark := 'Already counted: ' || what || ' is dated ' || to_char(s.dispatch_date, 'FMDD Mon')
                || ', so the ' || count_nm || ' includes it';
    END IF;
  ELSIF p_what IS NOT NULL THEN
    remark := 'Already counted: ' || what || ' is from before the ' || count_nm;
  END IF;

  UPDATE warehouse_products SET stock = cur_stock - drift WHERE id = p_product_id;
  INSERT INTO warehouse_entries
    (product_id, type, quantity, remarks, images, created_at, stock_before, stock_after, count_id)
  VALUES
    (p_product_id, 'adjustment', cur_stock - drift, remark, '{}', now(), cur_stock, cur_stock - drift, c.id);
  RETURN -drift;
END;
$$;

-- A manual recount becomes the item's new anchor.
CREATE OR REPLACE FUNCTION _warehouse_anchor_manual_recount()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_day DATE        := LEAST(_warehouse_day(NEW.created_at), _warehouse_day(NEW.recorded_at));
  v_at  TIMESTAMPTZ := _warehouse_moment(v_day, NEW.recorded_at, true);
BEGIN
  INSERT INTO warehouse_stock_counts
    (product_id, source, counted, count_date, recorded_at, count_at, status,
     system_at_count, resolved_at, baseline, anchored_at)
  VALUES
    (NEW.product_id, 'manual', NEW.quantity, v_day, NEW.recorded_at, v_at, 'applied',
     NEW.stock_before, now(), NEW.quantity - _warehouse_moved_since(NEW.product_id, v_at), clock_timestamp())
  RETURNING id INTO NEW.count_id;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION _warehouse_settle_entry()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  r RECORD;
BEGIN
  IF TG_OP = 'DELETE' THEN r := OLD; ELSE r := NEW; END IF;
  IF r.type = 'adjustment' THEN RETURN NULL; END IF;
  PERFORM _warehouse_settle_to_count(
    r.product_id, r.consignment_id,
    CASE WHEN TG_OP = 'DELETE' THEN 'a deleted entry' WHEN TG_OP = 'UPDATE' THEN 'an edited entry'
         ELSE 'an entry' END || ' dated ' || to_char(r.created_at AT TIME ZONE 'Asia/Kolkata', 'FMDD Mon'));
  RETURN NULL;
END;
$$;

-- Left today → the time it was set; another day → the start of that day.
CREATE OR REPLACE FUNCTION _warehouse_set_stock_at()
RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  NEW.stock_at := CASE WHEN NEW.dispatch_date IS NULL THEN NULL
                       ELSE _warehouse_moment(NEW.dispatch_date, now()) END;
  RETURN NEW;
END;
$$;

-- A date moved across the count changes whether the count saw the goods.
CREATE OR REPLACE FUNCTION _warehouse_settle_consignment()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  pid BIGINT;
BEGIN
  FOR pid IN SELECT DISTINCT product_id FROM warehouse_entries WHERE consignment_id = NEW.id ORDER BY 1 LOOP
    PERFORM _warehouse_settle_to_count(pid, NEW.id);
  END LOOP;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS warehouse_entries_anchor_recount ON warehouse_entries;
CREATE TRIGGER warehouse_entries_anchor_recount
  BEFORE INSERT ON warehouse_entries
  FOR EACH ROW WHEN (NEW.type = 'adjustment' AND NEW.count_id IS NULL)
  EXECUTE FUNCTION _warehouse_anchor_manual_recount();

-- Deferred: runs at commit, after the function has finished moving stock,
-- entries and dates.
DROP TRIGGER IF EXISTS warehouse_entries_settle ON warehouse_entries;
CREATE CONSTRAINT TRIGGER warehouse_entries_settle
  AFTER INSERT OR UPDATE OR DELETE ON warehouse_entries
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION _warehouse_settle_entry();

DROP TRIGGER IF EXISTS warehouse_planned_shipments_stock_at_ins ON warehouse_planned_shipments;
CREATE TRIGGER warehouse_planned_shipments_stock_at_ins
  BEFORE INSERT ON warehouse_planned_shipments
  FOR EACH ROW EXECUTE FUNCTION _warehouse_set_stock_at();

DROP TRIGGER IF EXISTS warehouse_planned_shipments_stock_at_upd ON warehouse_planned_shipments;
CREATE TRIGGER warehouse_planned_shipments_stock_at_upd
  BEFORE UPDATE ON warehouse_planned_shipments
  FOR EACH ROW WHEN (OLD.dispatch_date IS DISTINCT FROM NEW.dispatch_date)
  EXECUTE FUNCTION _warehouse_set_stock_at();

DROP TRIGGER IF EXISTS warehouse_planned_shipments_settle ON warehouse_planned_shipments;
CREATE CONSTRAINT TRIGGER warehouse_planned_shipments_settle
  AFTER UPDATE ON warehouse_planned_shipments
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW WHEN (OLD.dispatch_date IS DISTINCT FROM NEW.dispatch_date)
  EXECUTE FUNCTION _warehouse_settle_consignment();

-- Same as 011, and settles right away so the "short" list that
-- warehouse_save_consignment returns is read from the final stock.
CREATE OR REPLACE FUNCTION _warehouse_sync_consignment_hold(p_id BIGINT)
RETURNS INTEGER LANGUAGE plpgsql SET search_path = public AS $$
DECLARE
  hdr     RECORD;
  holds   BOOLEAN;
  target  JSONB;
  ts      TIMESTAMPTZ;
  remark  TEXT;
  written INTEGER;
  pid     BIGINT;
BEGIN
  SELECT * INTO hdr FROM warehouse_planned_shipments WHERE id = p_id;
  holds := _warehouse_consignment_holds(p_id);

  IF hdr.confirmation = 'tentative' THEN
    IF NOT holds THEN RETURN 0; END IF;
    target := '[]'::jsonb;
    ts     := now();
    remark := 'Consignment #' || p_id || ' marked tentative — stock returned';
  ELSE
    IF hdr.planned_deductions IS NULL THEN
      RAISE EXCEPTION 'Consignment #% has no component list stored. Open it and save it again.', p_id;
    END IF;
    target := hdr.planned_deductions;
    IF holds THEN
      -- Correction to stock it already took: dated when it was made.
      ts     := now();
      remark := 'Consignment #' || p_id || ' edited';
    ELSE
      -- First deduction (new, or just confirmed): dated on the dispatch date
      -- if that is past, else now.
      ts     := _warehouse_build_ts(LEAST(hdr.dispatch_date, _warehouse_today())::text);
      remark := 'Consignment #' || p_id
                || CASE WHEN hdr.dispatch_date > _warehouse_today()
                        THEN ' · ships ' || to_char(hdr.dispatch_date, 'FMDD Mon') ELSE '' END
                || COALESCE(' · ' || hdr.reference, '')
                || COALESCE(' · ' || hdr.notes, '');
    END IF;
  END IF;

  written := _warehouse_apply_consignment_delta(
    p_id, target, hdr.destination, remark, ts,
    CASE WHEN holds THEN '{}'::TEXT[] ELSE hdr.images END);

  FOR pid IN SELECT DISTINCT product_id FROM warehouse_entries WHERE consignment_id = p_id ORDER BY 1 LOOP
    PERFORM _warehouse_settle_to_count(pid, p_id);
  END LOOP;

  RETURN written;
END;
$$;

-- ═════════════════════════════════════════════════════════════════════════════
-- 5. Sheet counts: keep every one, compare, accept
-- ═════════════════════════════════════════════════════════════════════════════
-- Same columns as 006. An item recounted by hand after the count is 'superseded'.
CREATE OR REPLACE FUNCTION warehouse_sheet_reconciliation()
RETURNS TABLE (
  product_id        BIGINT,
  stock             INTEGER,
  sheet_stock       INTEGER,
  sheet_count_label TEXT,
  sheet_count_date  DATE,
  sheet_synced_at   TIMESTAMPTZ,
  sheet_status      TEXT,
  moved_since       INTEGER,
  system_at_count   INTEGER,
  diff              INTEGER,
  superseded        BOOLEAN
)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT p.id, p.stock, p.sheet_stock, p.sheet_count_label, p.sheet_count_date,
         p.sheet_synced_at, p.sheet_status,
         m.moved,
         p.stock - m.moved,
         CASE WHEN x.superseded THEN 0 ELSE p.sheet_stock - (p.stock - m.moved) END,
         x.superseded
  FROM warehouse_products p
  JOIN LATERAL (
    SELECT c.count_at FROM warehouse_stock_counts c
    WHERE c.product_id = p.id AND c.source = 'sheet' ORDER BY c.id DESC LIMIT 1
  ) c ON true
  CROSS JOIN LATERAL (SELECT _warehouse_moved_since(p.id, c.count_at) AS moved) m
  CROSS JOIN LATERAL (
    SELECT EXISTS (SELECT 1 FROM warehouse_stock_counts r
                   WHERE r.product_id = p.id AND r.source = 'manual' AND r.count_at > c.count_at) AS superseded
  ) x
  WHERE p.sheet_stock IS NOT NULL
$$;

-- Runs on every Inventory page load. A count is stored once, when it is new or
-- its number / date changed in the sheet. A count that agrees with the system
-- becomes the anchor without anyone pressing a button.
CREATE OR REPLACE FUNCTION warehouse_record_sheet_counts(p_counts JSONB)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  r        RECORD;
  p        RECORD;
  last     RECORD;
  v_day    DATE;
  v_at     TIMESTAMPTZ;
  recorded INTEGER := 0;
BEGIN
  FOR r IN
    SELECT (x->>'product_id')::BIGINT   AS product_id,
           (x->>'stock')::INTEGER       AS stock,
           NULLIF(x->>'label', '')      AS label,
           NULLIF(x->>'date', '')::date AS cdate
    FROM jsonb_array_elements(COALESCE(p_counts, '[]'::jsonb)) x
    ORDER BY 1                                   -- fixed lock order, no deadlocks
  LOOP
    SELECT * INTO p FROM warehouse_products WHERE id = r.product_id FOR UPDATE;
    CONTINUE WHEN NOT FOUND;
    recorded := recorded + 1;

    IF p.sheet_stock IS DISTINCT FROM r.stock OR p.sheet_count_date IS DISTINCT FROM r.cdate THEN
      p.sheet_status := 'open';
      IF r.stock IS NOT NULL THEN
        v_day := LEAST(COALESCE(r.cdate, _warehouse_today()), _warehouse_today());
        SELECT * INTO last FROM warehouse_stock_counts
        WHERE product_id = r.product_id AND source = 'sheet' ORDER BY id DESC LIMIT 1;

        IF FOUND AND last.count_date = v_day AND last.counted = r.stock THEN
          -- The cell was blank or unreadable for a while and is back: same count.
          p.sheet_status := CASE last.status WHEN 'open' THEN 'open' WHEN 'kept' THEN 'ignored' ELSE 'accepted' END;
        ELSE
          -- A number corrected on a later day is still the count taken back then.
          v_at := _warehouse_moment(v_day, now(), true);
          IF FOUND AND last.count_date = v_day AND v_day < _warehouse_today() THEN v_at := last.count_at; END IF;
          UPDATE warehouse_stock_counts SET status = 'replaced'
          WHERE product_id = r.product_id AND source = 'sheet' AND status = 'open';
          INSERT INTO warehouse_stock_counts (product_id, source, counted, label, count_date, count_at, status)
          VALUES (r.product_id, 'sheet', r.stock, r.label, v_day, v_at, 'open');
        END IF;
      END IF;
    END IF;

    UPDATE warehouse_products SET
      sheet_status = p.sheet_status, sheet_stock = r.stock, sheet_count_label = r.label,
      sheet_count_date = r.cdate, sheet_synced_at = now()
    WHERE id = r.product_id;
  END LOOP;

  FOR r IN
    SELECT q.product_id FROM warehouse_sheet_reconciliation() q
    WHERE q.sheet_status = 'open' AND q.diff = 0 AND NOT q.superseded
  LOOP
    PERFORM warehouse_resolve_sheet_diff(r.product_id, 'accept');
  END LOOP;

  RETURN jsonb_build_object('recorded', recorded);
END;
$$;

CREATE OR REPLACE FUNCTION warehouse_resolve_sheet_diff(p_product_id BIGINT, p_action TEXT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  cur_status TEXT;
  rec        RECORD;
  c          RECORD;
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
  SELECT * INTO c FROM warehouse_stock_counts
  WHERE product_id = p_product_id AND source = 'sheet' ORDER BY id DESC LIMIT 1;

  target := rec.stock + CASE WHEN p_action = 'accept' THEN rec.diff ELSE 0 END;

  UPDATE warehouse_stock_counts SET
    status          = CASE WHEN p_action = 'ignore' OR rec.superseded THEN 'kept'
                           WHEN rec.diff = 0 THEN 'matched' ELSE 'applied' END,
    system_at_count = rec.system_at_count,
    resolved_at     = now(),
    baseline        = CASE WHEN p_action = 'accept' AND NOT rec.superseded
                           THEN target - _warehouse_moved_since(p_product_id, c.count_at) END,
    anchored_at     = CASE WHEN p_action = 'accept' AND NOT rec.superseded THEN clock_timestamp() END
  WHERE id = c.id;

  IF target <> rec.stock THEN
    UPDATE warehouse_products SET stock = target WHERE id = p_product_id;
    INSERT INTO warehouse_entries
      (product_id, type, quantity, remarks, images, created_at, stock_before, stock_after, count_id)
    VALUES
      (p_product_id, 'adjustment', target,
       'Warehouse sheet count (' || COALESCE(rec.sheet_count_label, c.count_date::text) || ')'
         || CASE WHEN rec.moved_since <> 0
                 THEN ' + ' || rec.moved_since || ' moved since' ELSE '' END,
       '{}', now(), rec.stock, target, c.id);
  END IF;

  UPDATE warehouse_products
  SET sheet_status = CASE WHEN p_action = 'accept' THEN 'accepted' ELSE 'ignored' END
  WHERE id = p_product_id;

  RETURN jsonb_build_object('product_id', p_product_id, 'action', p_action,
                            'diff', rec.diff, 'new_stock', target);
END;
$$;

-- ═════════════════════════════════════════════════════════════════════════════
-- 6. Entry functions: dates now decide stock, so they must be right
-- ═════════════════════════════════════════════════════════════════════════════
-- Same as 016, plus stock_before / stock_after (they were left empty), and a
-- recount can't be back-dated: it sets today's stock, so an old date would skip
-- everything logged since.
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
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  prod       RECORD;
  entry      RECORD;
  next_stock int;
  ts         timestamptz := _warehouse_build_ts(p_entry_date);
BEGIN
  IF p_type = 'adjustment' AND _warehouse_day(ts) <> _warehouse_today() THEN
    RAISE EXCEPTION 'A recount sets today''s stock, so it must be dated today.';
  END IF;

  SELECT id, stock INTO prod FROM warehouse_products WHERE id = p_product_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product not found.'; END IF;

  next_stock := prod.stock;
  IF p_type = 'add'        THEN next_stock := next_stock + p_quantity;
  ELSIF p_type = 'remove'  THEN next_stock := next_stock - p_quantity;
  ELSIF p_type = 'adjustment' THEN next_stock := p_quantity;
  END IF;

  UPDATE warehouse_products SET stock = next_stock WHERE id = prod.id;

  INSERT INTO warehouse_entries(product_id, type, quantity, source, destination, remarks, images, created_at,
                                stock_before, stock_after)
  VALUES (prod.id, p_type, p_quantity, p_source, p_destination, p_remarks, p_image_urls, ts,
          prod.stock, next_stock)
  RETURNING * INTO entry;

  RETURN to_jsonb(entry);
END;
$$;

-- Same as before, but the date is an India date. They glued it to the UTC
-- clock, so anything logged between 00:00 and 05:30 IST landed a day late.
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
  ts timestamptz := _warehouse_build_ts(p_entry_date); first_row bool := true;
  v_before int; v_after int;
BEGIN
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

CREATE OR REPLACE FUNCTION bulk_add_by_id(
  p_additions  jsonb,
  p_source     text,
  p_remarks    text   DEFAULT NULL,
  p_entry_date text   DEFAULT NULL,
  p_image_urls text[] DEFAULT '{}'
) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  item jsonb; prod_id bigint; qty int;
  ts timestamptz := _warehouse_build_ts(p_entry_date); first_row bool := true;
  v_before int; v_after int;
BEGIN
  FOR item IN SELECT * FROM jsonb_array_elements(p_additions) LOOP
    prod_id := (item->>'product_id')::bigint; qty := (item->>'quantity')::int;
    SELECT stock INTO v_before FROM warehouse_products WHERE id = prod_id FOR UPDATE;
    IF v_before IS NULL THEN RAISE EXCEPTION 'Product id % not found.', prod_id; END IF;
    v_after := v_before + qty;
    UPDATE warehouse_products SET stock = v_after WHERE id = prod_id;
    INSERT INTO warehouse_entries(product_id, type, quantity, source, remarks, images, created_at, stock_before, stock_after)
    VALUES (prod_id, 'add', qty, p_source, p_remarks,
            CASE WHEN first_row THEN p_image_urls ELSE '{}' END, ts, v_before, v_after);
    first_row := false;
  END LOOP;
END;
$$;

-- ═════════════════════════════════════════════════════════════════════════════
-- 7. Ledger: one item, in the order things happened, with a running balance
-- ═════════════════════════════════════════════════════════════════════════════
-- Balances are worked back from today's stock, so the last row always equals
-- System Stock. Corrections sit at the count they belong to, not at the time
-- they were made, so the balance on an accepted sheet count IS that count.
CREATE OR REPLACE FUNCTION warehouse_item_ledger(p_product_id BIGINT)
RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  WITH ev AS (
    SELECT 'entry' AS kind, e.id, e.count_id,
           COALESCE(c.count_at,
             _warehouse_entry_moment(e.created_at, e.recorded_at, s.dispatch_date, s.stock_at, s.created_at)) AS at,
           COALESCE(c.count_date, s.dispatch_date,
             LEAST(_warehouse_day(e.created_at), _warehouse_day(e.recorded_at))) AS day,
           e.recorded_at, e.type,
           CASE e.type WHEN 'add' THEN e.quantity WHEN 'remove' THEN -e.quantity
                       WHEN 'adjustment' THEN COALESCE(e.stock_after - e.stock_before, 0) ELSE 0 END AS change,
           e.source, e.destination, e.remarks, e.consignment_id,
           NULL::INTEGER AS counted, NULL::INTEGER AS system_at_count, NULL::TEXT AS label, NULL::TEXT AS status,
           NULL::TIMESTAMPTZ AS anchored_at
    FROM warehouse_entries e
    LEFT JOIN warehouse_planned_shipments s ON s.id = e.consignment_id
    LEFT JOIN warehouse_stock_counts c ON c.id = e.count_id
    WHERE e.product_id = p_product_id
    UNION ALL
    SELECT 'count', c.id, c.id, c.count_at, c.count_date, c.recorded_at, c.source, 0,
           NULL, NULL, NULL, NULL, c.counted, c.system_at_count, c.label, c.status, c.anchored_at
    FROM warehouse_stock_counts c WHERE c.product_id = p_product_id
  ), bal AS (
    SELECT ev.*,
           ROW_NUMBER() OVER w AS seq,
           p.stock - SUM(change) OVER () + SUM(change) OVER w AS balance
    FROM ev CROSS JOIN (SELECT stock FROM warehouse_products WHERE id = p_product_id) p
    WINDOW w AS (ORDER BY ev.at, COALESCE(ev.count_id, 0), (ev.kind = 'count'), ev.recorded_at, ev.id
                 ROWS UNBOUNDED PRECEDING)
  )
  SELECT jsonb_build_object(
    'product_id', p.id, 'name', p.name, 'item_code', p.item_code, 'stock', p.stock,
    'today', _warehouse_today(),
    'opening', p.stock - COALESCE((SELECT SUM(change) FROM ev), 0),
    'rows', COALESCE((SELECT jsonb_agg(to_jsonb(bal) ORDER BY bal.seq) FROM bal), '[]'::jsonb))
  FROM warehouse_products p WHERE p.id = p_product_id
$$;

-- ═════════════════════════════════════════════════════════════════════════════
-- 8. Grants
-- ═════════════════════════════════════════════════════════════════════════════
REVOKE EXECUTE ON FUNCTION _warehouse_settle_to_count(BIGINT, BIGINT, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION _warehouse_moved_since(BIGINT, TIMESTAMPTZ)      FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION _warehouse_anchor_manual_recount()               FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION _warehouse_settle_entry()                        FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION _warehouse_settle_consignment()                  FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION warehouse_item_ledger(BIGINT)                    FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION _warehouse_settle_to_count(BIGINT, BIGINT, TEXT) TO service_role;
GRANT  EXECUTE ON FUNCTION _warehouse_moved_since(BIGINT, TIMESTAMPTZ)      TO service_role;
GRANT  EXECUTE ON FUNCTION warehouse_item_ledger(BIGINT)                    TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';

COMMIT;
