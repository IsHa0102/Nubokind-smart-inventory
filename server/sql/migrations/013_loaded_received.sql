-- ─────────────────────────────────────────────────────────────────────────────
-- Migration 013: Mark a consignment Dispatched (loaded) and Received by hand
-- Run once in the Supabase SQL Editor (after 012). Safe to re-run.
--
-- status = 'dispatched' flips on its own when the dispatch date arrives (sql/006).
-- That says when stock left on paper, not what happened at the dock. Two manual
-- marks record what really happened:
--
--   loaded_at   — someone marked it Dispatched: the goods are on the truck.
--   received_at — someone marked it Received: the right warehouse has them.
--
-- Neither mark moves stock: a confirmed consignment's stock already left when it
-- was logged. Rules (warehouse_mark_consignment):
--   * Only confirmed consignments (scheduled or dispatched) can be marked
--     Dispatched; a tentative one must be confirmed first.
--   * Marking Dispatched before its dispatch date moves the date to today and
--     sets status 'dispatched' — it left early.
--   * Received needs Dispatched first. Dispatched can only be undone while it
--     isn't Received.
--
-- Backfill: consignments already dispatched on an earlier day count as loaded
-- on their dispatch date. Received is left blank for people to mark.
-- ─────────────────────────────────────────────────────────────────────────────

ALTER TABLE warehouse_planned_shipments
  ADD COLUMN IF NOT EXISTS loaded_at   TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS received_at TIMESTAMPTZ;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'warehouse_planned_shipments_received_after_loaded') THEN
    ALTER TABLE warehouse_planned_shipments
      ADD CONSTRAINT warehouse_planned_shipments_received_after_loaded
      CHECK (received_at IS NULL OR loaded_at IS NOT NULL);
  END IF;
END $$;

UPDATE warehouse_planned_shipments
SET loaded_at = (dispatch_date + time '12:00') AT TIME ZONE 'Asia/Kolkata'
WHERE status = 'dispatched'
  AND loaded_at IS NULL
  AND dispatch_date IS NOT NULL
  AND dispatch_date < _warehouse_today();

-- p_step: 'loaded' | 'received'. p_done: true marks it, false undoes it.
-- Returns the updated row.
CREATE OR REPLACE FUNCTION warehouse_mark_consignment(p_id BIGINT, p_step TEXT, p_done BOOLEAN)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  hdr RECORD;
  out RECORD;
BEGIN
  SELECT * INTO hdr FROM warehouse_planned_shipments WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Consignment #% not found.', p_id; END IF;

  IF p_step = 'loaded' THEN
    IF p_done THEN
      IF hdr.status NOT IN ('scheduled', 'dispatched') THEN
        RAISE EXCEPTION 'Consignment #% is %; only scheduled consignments can be marked dispatched.', p_id, hdr.status;
      END IF;
      IF hdr.confirmation = 'tentative' THEN
        RAISE EXCEPTION 'Consignment #% is tentative. Confirm it first, so its stock is deducted.', p_id;
      END IF;
      IF hdr.dispatch_error IS NOT NULL THEN
        RAISE EXCEPTION 'Consignment #% could not deduct its stock. Fix that and save it again first.', p_id;
      END IF;
      UPDATE warehouse_planned_shipments
      SET loaded_at     = COALESCE(loaded_at, now()),
          status        = 'dispatched',
          dispatch_date = CASE WHEN dispatch_date IS NULL OR dispatch_date > _warehouse_today()
                               THEN _warehouse_today() ELSE dispatch_date END,
          updated_at    = now()
      WHERE id = p_id;
    ELSE
      IF hdr.received_at IS NOT NULL THEN
        RAISE EXCEPTION 'Consignment #% is already received. Undo Received first.', p_id;
      END IF;
      UPDATE warehouse_planned_shipments SET loaded_at = NULL, updated_at = now() WHERE id = p_id;
    END IF;

  ELSIF p_step = 'received' THEN
    IF p_done THEN
      IF hdr.loaded_at IS NULL THEN
        RAISE EXCEPTION 'Consignment #% is not marked dispatched yet.', p_id;
      END IF;
      UPDATE warehouse_planned_shipments
      SET received_at = COALESCE(received_at, now()), updated_at = now()
      WHERE id = p_id;
    ELSE
      UPDATE warehouse_planned_shipments SET received_at = NULL, updated_at = now() WHERE id = p_id;
    END IF;

  ELSE
    RAISE EXCEPTION 'Unknown step "%". Use loaded or received.', p_step;
  END IF;

  SELECT * INTO out FROM warehouse_planned_shipments WHERE id = p_id;
  RETURN to_jsonb(out);
END;
$$;

REVOKE EXECUTE ON FUNCTION warehouse_mark_consignment(BIGINT, TEXT, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION warehouse_mark_consignment(BIGINT, TEXT, BOOLEAN) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
