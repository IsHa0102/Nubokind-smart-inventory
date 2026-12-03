-- ─────────────────────────────────────────────────────────────────────────────
-- Migration 012: Consignment location; dispatch date editable from the table;
--                today's consignments still count as not-yet-left
-- Run once in the Supabase SQL Editor (after 011). Safe to re-run.
--
-- 1. location: city / feeder on the platform ("Sonepat" for a "Blinkit
--    Warehouse" consignment). Plain text; options live in
--    client/src/lib/locations.js. Defaulted from the R.O. / invoice on import.
--
-- 2. warehouse_update_consignment_meta gains p_dispatch_date and p_location,
--    so the schedule table can move a consignment's date and set its location
--    without the full form. NULL keeps the current value; '' clears location.
--    Moving the date moves no stock: a confirmed consignment's stock already
--    left when it was logged. Only the status follows the new date.
--
-- 3. "Already left" now means dispatched on an earlier day. A consignment
--    dated today is marked dispatched (stock and History unchanged), but the
--    pickup can still be this evening, so it can still be moved to a later
--    date or made tentative, in both the quick edit and the full save.
-- ─────────────────────────────────────────────────────────────────────────────

ALTER TABLE warehouse_planned_shipments ADD COLUMN IF NOT EXISTS location TEXT;

-- Left the warehouse on an earlier day: date and confirmation are history now.
CREATE OR REPLACE FUNCTION _warehouse_consignment_left(p_status TEXT, p_dispatch_date DATE)
RETURNS BOOLEAN LANGUAGE sql STABLE SET search_path = public AS $$
  SELECT p_status = 'dispatched' AND p_dispatch_date < _warehouse_today()
$$;

-- ═════════════════════════════════════════════════════════════════════════════
-- 1. Full save. Same as 011 plus p_location; "already sent" per the rule above.
-- ═════════════════════════════════════════════════════════════════════════════
DROP FUNCTION IF EXISTS warehouse_save_consignment(
  BIGINT, TEXT, TEXT, TEXT, TEXT, INTEGER, JSONB, JSONB, TEXT[], TEXT, TEXT, TEXT, TEXT);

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
  p_transport         TEXT   DEFAULT NULL,
  p_location          TEXT   DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  hdr            RECORD;
  cid            BIGINT;
  was_sent       BOOLEAN := false;   -- dispatched on an earlier day
  prev_date      DATE;
  prev_conf      TEXT;
  prev_transport TEXT;
  prev_location  TEXT;
  v_date         DATE;
  v_status       TEXT;
  v_appt         DATE;
  v_conf         TEXT;
  v_transport    TEXT;
  v_location     TEXT;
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
    was_sent       := _warehouse_consignment_left(hdr.status, hdr.dispatch_date);
    prev_date      := hdr.dispatch_date;
    prev_conf      := hdr.confirmation;
    prev_transport := hdr.transport;
    prev_location  := hdr.location;
  END IF;

  v_date := COALESCE(NULLIF(p_dispatch_date, '')::date, prev_date, _warehouse_today());

  v_appt := NULLIF(p_appointment_date, '')::date;
  IF v_appt IS NOT NULL AND v_appt < v_date THEN
    RAISE EXCEPTION 'Appointment date (%) can''t be before the dispatch date (%).', v_appt, v_date;
  END IF;

  v_conf := COALESCE(NULLIF(lower(btrim(p_confirmation)), ''), prev_conf, 'confirmed');
  IF v_conf NOT IN ('confirmed', 'tentative') THEN
    RAISE EXCEPTION 'Confirmation must be confirmed or tentative, not "%".', p_confirmation;
  END IF;

  v_transport := COALESCE(NULLIF(btrim(p_transport), ''), prev_transport);
  -- NULL keeps what it had; '' clears it.
  v_location  := CASE WHEN p_location IS NULL THEN prev_location ELSE NULLIF(btrim(p_location), '') END;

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
       planned_deductions, source_document, appointment_date, confirmation, transport, location, updated_at)
    VALUES
      (p_destination, v_status, NULLIF(p_notes, ''), v_date, NULLIF(p_reference, ''),
       p_corrugation_boxes, COALESCE(p_image_urls, '{}'), p_deductions,
       NULLIF(p_source_document, ''), v_appt, v_conf, v_transport, v_location, now())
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
      location           = v_location,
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
                            'location', v_location,
                            'entries_written', written, 'edited', p_id IS NOT NULL,
                            'short', CASE WHEN v_conf = 'confirmed'
                                          THEN _warehouse_shortages(p_deductions) ELSE '[]'::jsonb END);
END;
$$;

-- ═════════════════════════════════════════════════════════════════════════════
-- 2. Quick edit from the schedule table: dispatch date, location, appointment,
--    transport, confirmation. NULL date / location keeps the current one.
-- ═════════════════════════════════════════════════════════════════════════════
DROP FUNCTION IF EXISTS warehouse_update_consignment_meta(BIGINT, TEXT, TEXT, TEXT);

CREATE OR REPLACE FUNCTION warehouse_update_consignment_meta(
  p_id               BIGINT,
  p_appointment_date TEXT,
  p_transport        TEXT,
  p_confirmation     TEXT,
  p_dispatch_date    TEXT DEFAULT NULL,
  p_location         TEXT DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  hdr      RECORD;
  was_sent BOOLEAN;
  v_date   DATE;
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
  was_sent := _warehouse_consignment_left(hdr.status, hdr.dispatch_date);

  v_conf := COALESCE(NULLIF(lower(btrim(p_confirmation)), ''), hdr.confirmation);
  IF v_conf NOT IN ('confirmed', 'tentative') THEN
    RAISE EXCEPTION 'Confirmation must be confirmed or tentative, not "%".', p_confirmation;
  END IF;
  IF was_sent AND v_conf = 'tentative' THEN
    RAISE EXCEPTION 'Consignment #% has already been dispatched, so it can''t be tentative.', p_id;
  END IF;

  v_date := COALESCE(NULLIF(p_dispatch_date, '')::date, hdr.dispatch_date);
  IF was_sent AND v_date > _warehouse_today() THEN
    RAISE EXCEPTION 'Consignment #% has already been dispatched, so its date can''t be in the future.', p_id;
  END IF;

  v_appt := NULLIF(p_appointment_date, '')::date;
  IF v_appt IS NOT NULL AND v_appt < v_date THEN
    RAISE EXCEPTION 'Appointment date (%) can''t be before the dispatch date (%).', v_appt, v_date;
  END IF;

  v_status := _warehouse_consignment_status(v_conf, v_date);

  UPDATE warehouse_planned_shipments SET
    dispatch_date    = v_date,
    location         = CASE WHEN p_location IS NULL THEN location ELSE NULLIF(btrim(p_location), '') END,
    appointment_date = v_appt,
    transport        = NULLIF(btrim(p_transport), ''),
    confirmation     = v_conf,
    status           = v_status,
    dispatch_error   = NULL,
    updated_at       = now()
  WHERE id = p_id;

  written := _warehouse_sync_consignment_hold(p_id);

  RETURN jsonb_build_object('id', p_id, 'status', v_status, 'confirmation', v_conf,
                            'dispatch_date', v_date, 'entries_written', written,
                            'short', CASE WHEN v_conf = 'confirmed'
                                          THEN _warehouse_shortages(hdr.planned_deductions) ELSE '[]'::jsonb END);
END;
$$;

-- ═════════════════════════════════════════════════════════════════════════════
-- 3. Grants
-- ═════════════════════════════════════════════════════════════════════════════
REVOKE EXECUTE ON FUNCTION _warehouse_consignment_left(TEXT, DATE) FROM PUBLIC, anon;

REVOKE EXECUTE ON FUNCTION warehouse_save_consignment(
  BIGINT, TEXT, TEXT, TEXT, TEXT, INTEGER, JSONB, JSONB, TEXT[], TEXT, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION warehouse_save_consignment(
  BIGINT, TEXT, TEXT, TEXT, TEXT, INTEGER, JSONB, JSONB, TEXT[], TEXT, TEXT, TEXT, TEXT, TEXT)
  TO authenticated, service_role;

REVOKE EXECUTE ON FUNCTION warehouse_update_consignment_meta(BIGINT, TEXT, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION warehouse_update_consignment_meta(BIGINT, TEXT, TEXT, TEXT, TEXT, TEXT)
  TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
