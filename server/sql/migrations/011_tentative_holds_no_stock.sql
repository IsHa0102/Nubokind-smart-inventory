-- ─────────────────────────────────────────────────────────────────────────────
-- Migration 011: Tentative consignments hold no stock
-- Run once in the Supabase SQL Editor (after 010). Safe to re-run.
--
-- Before: confirmation was a label; every consignment deducted on logging.
-- Now:
--   tentative  → holds nothing. Saving one, or switching one to tentative,
--                returns whatever it held (History: "marked tentative — stock
--                returned"). Status stays 'scheduled' even once its date has
--                passed, and the daily auto-dispatch skips it: a plan that
--                was never confirmed never "ships" on its own.
--   confirmed  → deducts its full component list at that moment (first
--                deduction dated like a fresh log), then behaves as before:
--                'scheduled' until its date, 'dispatched' after.
--   dispatched → can't be made tentative; it has physically left.
--
-- One helper, _warehouse_sync_consignment_hold, makes what a consignment holds
-- match its header (confirmation + planned_deductions). Both the full save and
-- the schedule-table quick edit call it, so the rule lives in one place.
--
-- NOTE: don't re-run 007's backfill block after this. It deducts any live
-- consignment with no History entries, which now includes tentative ones.
-- ─────────────────────────────────────────────────────────────────────────────

-- Does this consignment currently hold any stock? (net of its History entries)
CREATE OR REPLACE FUNCTION _warehouse_consignment_holds(p_id BIGINT)
RETURNS BOOLEAN LANGUAGE sql STABLE SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM warehouse_entries
    WHERE consignment_id = p_id
    GROUP BY product_id
    HAVING SUM(CASE type WHEN 'remove' THEN quantity WHEN 'add' THEN -quantity ELSE 0 END) <> 0
  )
$$;

-- Make what the consignment holds match its header. Returns entries written.
-- Caller must already hold the header row lock.
CREATE OR REPLACE FUNCTION _warehouse_sync_consignment_hold(p_id BIGINT)
RETURNS INTEGER LANGUAGE plpgsql SET search_path = public AS $$
DECLARE
  hdr    RECORD;
  holds  BOOLEAN;
  target JSONB;
  ts     TIMESTAMPTZ;
  remark TEXT;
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

  RETURN _warehouse_apply_consignment_delta(
    p_id, target, hdr.destination, remark, ts,
    CASE WHEN holds THEN '{}'::TEXT[] ELSE hdr.images END);
END;
$$;

-- Status from confirmation + date. Tentative never auto-dispatches.
CREATE OR REPLACE FUNCTION _warehouse_consignment_status(p_confirmation TEXT, p_dispatch_date DATE)
RETURNS TEXT LANGUAGE sql STABLE SET search_path = public AS $$
  SELECT CASE
    WHEN p_confirmation = 'tentative'          THEN 'scheduled'
    WHEN p_dispatch_date > _warehouse_today()  THEN 'scheduled'
    ELSE 'dispatched'
  END
$$;

-- ═════════════════════════════════════════════════════════════════════════════
-- 1. Full save (form, template, challan, Stock Entry). Same signature as 010.
-- ═════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION warehouse_save_consignment(
  p_id                BIGINT,
  p_destination       TEXT,
  p_dispatch_date     TEXT,
  p_reference         TEXT,
  p_notes             TEXT,
  p_corrugation_boxes INTEGER,
  p_lines             JSONB,
  p_deductions        JSONB,
  p_image_urls        TEXT[] DEFAULT '{}',
  p_source_document   TEXT   DEFAULT NULL,
  p_appointment_date  TEXT   DEFAULT NULL,
  p_confirmation      TEXT   DEFAULT NULL,
  p_transport         TEXT   DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  hdr            RECORD;
  cid            BIGINT;
  was_sent       BOOLEAN := false;   -- already dispatched
  prev_date      DATE;
  prev_conf      TEXT;
  prev_transport TEXT;
  v_date         DATE;
  v_status       TEXT;
  v_appt         DATE;
  v_conf         TEXT;
  v_transport    TEXT;
  written        INTEGER;
BEGIN
  IF p_destination IS NULL OR btrim(p_destination) = '' THEN
    RAISE EXCEPTION 'Destination is required.';
  END IF;
  IF p_lines IS NULL OR jsonb_array_length(p_lines) = 0 THEN
    RAISE EXCEPTION 'A consignment needs at least one SKU line.';
  END IF;

  IF p_id IS NOT NULL THEN
    SELECT * INTO hdr FROM warehouse_planned_shipments WHERE id = p_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Consignment #% not found.', p_id; END IF;
    IF hdr.status = 'cancelled' THEN
      RAISE EXCEPTION 'Consignment #% is cancelled and cannot be changed.', p_id;
    END IF;
    was_sent       := hdr.status = 'dispatched';
    prev_date      := hdr.dispatch_date;
    prev_conf      := hdr.confirmation;
    prev_transport := hdr.transport;
  END IF;

  v_date := COALESCE(NULLIF(p_dispatch_date, '')::date, prev_date, _warehouse_today());

  v_appt := NULLIF(p_appointment_date, '')::date;
  IF v_appt IS NOT NULL AND v_appt < v_date THEN
    RAISE EXCEPTION 'Appointment date (%) can''t be before the dispatch date (%).', v_appt, v_date;
  END IF;

  -- NULL keeps what an edited consignment already had; new ones default to confirmed.
  v_conf := COALESCE(NULLIF(lower(btrim(p_confirmation)), ''), prev_conf, 'confirmed');
  IF v_conf NOT IN ('confirmed', 'tentative') THEN
    RAISE EXCEPTION 'Confirmation must be confirmed or tentative, not "%".', p_confirmation;
  END IF;

  -- NULL keeps what an edited consignment already had. The app fills the
  -- default per destination (client/src/lib/transport.js).
  v_transport := COALESCE(NULLIF(btrim(p_transport), ''), prev_transport);

  IF was_sent AND v_date > _warehouse_today() THEN
    RAISE EXCEPTION 'Consignment #% has already been dispatched, so its date can''t be in the future.', p_id;
  END IF;
  IF was_sent AND v_conf = 'tentative' THEN
    RAISE EXCEPTION 'Consignment #% has already been dispatched, so it can''t be tentative.', p_id;
  END IF;

  v_status := _warehouse_consignment_status(v_conf, v_date);

  IF p_id IS NULL THEN
    INSERT INTO warehouse_planned_shipments
      (destination, status, notes, dispatch_date, reference, corrugation_boxes, images,
       planned_deductions, source_document, appointment_date, confirmation, transport, updated_at)
    VALUES
      (p_destination, v_status, NULLIF(p_notes, ''), v_date, NULLIF(p_reference, ''),
       p_corrugation_boxes, COALESCE(p_image_urls, '{}'), p_deductions,
       NULLIF(p_source_document, ''), v_appt, v_conf, v_transport, now())
    RETURNING id INTO cid;
  ELSE
    cid := p_id;
    UPDATE warehouse_planned_shipments SET
      destination        = p_destination,
      status             = v_status,
      notes              = NULLIF(p_notes, ''),
      dispatch_date      = v_date,
      appointment_date   = v_appt,
      confirmation       = v_conf,
      transport          = v_transport,
      reference          = NULLIF(p_reference, ''),
      corrugation_boxes  = p_corrugation_boxes,
      images             = CASE WHEN cardinality(COALESCE(p_image_urls, '{}')) > 0
                                THEN images || p_image_urls ELSE images END,
      planned_deductions = p_deductions,
      dispatch_error     = NULL,
      source_document    = COALESCE(NULLIF(p_source_document, ''), source_document),
      updated_at         = now()
    WHERE id = cid;

    DELETE FROM warehouse_planned_shipment_lines WHERE shipment_id = cid;
  END IF;

  INSERT INTO warehouse_planned_shipment_lines (shipment_id, sku_key, variant_key, master_id, quantity, label)
  SELECT cid, l->>'sku_key', NULLIF(l->>'variant_key', ''), NULLIF(l->>'master_id', ''),
         (l->>'quantity')::INTEGER, l->>'label'
  FROM jsonb_array_elements(p_lines) l;

  written := _warehouse_sync_consignment_hold(cid);

  RETURN jsonb_build_object('id', cid, 'status', v_status, 'dispatch_date', v_date,
                            'appointment_date', v_appt, 'confirmation', v_conf, 'transport', v_transport,
                            'entries_written', written, 'edited', p_id IS NOT NULL,
                            'short', CASE WHEN v_conf = 'confirmed'
                                          THEN _warehouse_shortages(p_deductions) ELSE '[]'::jsonb END);
END;
$$;

-- ═════════════════════════════════════════════════════════════════════════════
-- 2. Quick edit from the schedule table: appointment, transport, confirmation.
--    Lines and dates go through the full save. Confirming deducts; making
--    tentative returns stock.
-- ═════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION warehouse_update_consignment_meta(
  p_id               BIGINT,
  p_appointment_date TEXT,
  p_transport        TEXT,
  p_confirmation     TEXT
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  hdr      RECORD;
  v_appt   DATE;
  v_conf   TEXT;
  v_status TEXT;
  written  INTEGER;
BEGIN
  SELECT * INTO hdr FROM warehouse_planned_shipments WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Consignment #% not found.', p_id; END IF;
  IF hdr.status NOT IN ('scheduled', 'dispatched') THEN
    RAISE EXCEPTION 'Consignment #% is % and cannot be changed here.', p_id, hdr.status;
  END IF;

  v_conf := COALESCE(NULLIF(lower(btrim(p_confirmation)), ''), hdr.confirmation);
  IF v_conf NOT IN ('confirmed', 'tentative') THEN
    RAISE EXCEPTION 'Confirmation must be confirmed or tentative, not "%".', p_confirmation;
  END IF;
  IF hdr.status = 'dispatched' AND v_conf = 'tentative' THEN
    RAISE EXCEPTION 'Consignment #% has already been dispatched, so it can''t be tentative.', p_id;
  END IF;

  v_appt := NULLIF(p_appointment_date, '')::date;
  IF v_appt IS NOT NULL AND v_appt < hdr.dispatch_date THEN
    RAISE EXCEPTION 'Appointment date (%) can''t be before the dispatch date (%).', v_appt, hdr.dispatch_date;
  END IF;

  v_status := _warehouse_consignment_status(v_conf, hdr.dispatch_date);

  UPDATE warehouse_planned_shipments SET
    appointment_date = v_appt,
    transport        = NULLIF(btrim(p_transport), ''),
    confirmation     = v_conf,
    status           = v_status,
    dispatch_error   = NULL,
    updated_at       = now()
  WHERE id = p_id;

  written := _warehouse_sync_consignment_hold(p_id);

  RETURN jsonb_build_object('id', p_id, 'status', v_status, 'confirmation', v_conf,
                            'entries_written', written,
                            'short', CASE WHEN v_conf = 'confirmed'
                                          THEN _warehouse_shortages(hdr.planned_deductions) ELSE '[]'::jsonb END);
END;
$$;

-- ═════════════════════════════════════════════════════════════════════════════
-- 3. Daily auto-dispatch: same as 006, but tentative consignments are skipped.
-- ═════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION warehouse_dispatch_due_consignments()
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  r          RECORD;
  written    INTEGER;
  dispatched JSONB := '[]'::jsonb;
  failed     JSONB := '[]'::jsonb;
BEGIN
  FOR r IN
    SELECT * FROM warehouse_planned_shipments
    WHERE status = 'scheduled' AND dispatch_date <= _warehouse_today()
      AND confirmation <> 'tentative'
    ORDER BY dispatch_date, id
    FOR UPDATE SKIP LOCKED
  LOOP
    BEGIN
      IF r.planned_deductions IS NULL THEN
        RAISE EXCEPTION 'No component list stored. Open and save the consignment again.';
      END IF;

      written := _warehouse_apply_consignment_delta(
        r.id, r.planned_deductions, r.destination,
        'Consignment #' || r.id
          || COALESCE(' · ' || r.reference, '')
          || COALESCE(' · ' || r.notes, ''),
        _warehouse_build_ts(r.dispatch_date::text), r.images);

      UPDATE warehouse_planned_shipments
      SET status = 'dispatched', dispatch_error = NULL, updated_at = now()
      WHERE id = r.id;

      dispatched := dispatched || jsonb_build_object('id', r.id, 'entries_written', written);
    EXCEPTION WHEN OTHERS THEN
      UPDATE warehouse_planned_shipments
      SET dispatch_error = SQLERRM, updated_at = now()
      WHERE id = r.id;
      failed := failed || jsonb_build_object('id', r.id, 'error', SQLERRM);
    END;
  END LOOP;

  RETURN jsonb_build_object('dispatched', dispatched, 'failed', failed);
END;
$$;

-- ═════════════════════════════════════════════════════════════════════════════
-- 4. Existing rows marked tentative under 009/010 (when it was only a label)
-- ═════════════════════════════════════════════════════════════════════════════
DO $$
DECLARE
  r        RECORD;
  n_sent   INTEGER;
  n_return INTEGER := 0;
BEGIN
  -- Already left the warehouse: it happened, so it's confirmed. Stock stays out.
  UPDATE warehouse_planned_shipments
  SET confirmation = 'confirmed', updated_at = now()
  WHERE status = 'dispatched' AND confirmation = 'tentative';
  GET DIAGNOSTICS n_sent = ROW_COUNT;

  -- Not shipped yet: give back what it took.
  FOR r IN
    SELECT id FROM warehouse_planned_shipments
    WHERE status = 'scheduled' AND confirmation = 'tentative'
    ORDER BY id
    FOR UPDATE
  LOOP
    IF _warehouse_sync_consignment_hold(r.id) > 0 THEN n_return := n_return + 1; END IF;
  END LOOP;

  RAISE NOTICE '011: % dispatched tentative consignment(s) set to confirmed; % tentative consignment(s) had stock returned.',
    n_sent, n_return;
END $$;

-- ═════════════════════════════════════════════════════════════════════════════
-- 5. Grants
-- ═════════════════════════════════════════════════════════════════════════════
REVOKE EXECUTE ON FUNCTION _warehouse_consignment_holds(BIGINT)            FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION _warehouse_sync_consignment_hold(BIGINT)        FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION _warehouse_consignment_status(TEXT, DATE)       FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION warehouse_update_consignment_meta(BIGINT,TEXT,TEXT,TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION warehouse_update_consignment_meta(BIGINT,TEXT,TEXT,TEXT)
  TO authenticated, service_role;
