-- ─────────────────────────────────────────────────────────────────────────────
-- Migration 010: Transport on consignments (who carries it)
-- Run once in the Supabase SQL Editor (after 009). Safe to re-run.
--
-- transport = 'Dinesh' (our warehouse person), 'Amazon pickup' or
-- 'Safe Express' (courier). Plain text, not a CHECK list, so a new carrier
-- only needs adding to TRANSPORT_OPTIONS in client/src/lib/transport.js.
--
-- Default per destination (same rule as defaultTransport() in transport.js):
--   Amazon …            → Amazon pickup
--   eShop … Gurgaon     → Dinesh
--   eShop … Mumbai      → Safe Express
--   Blinkit … Faridabad → Dinesh
--   any other Blinkit   → Safe Express
--   anything else       → no default; picked by hand
--
-- Also: appointment_date may never be before dispatch_date (the save function
-- already refuses it; this guards direct edits from the schedule table).
-- ─────────────────────────────────────────────────────────────────────────────

ALTER TABLE warehouse_planned_shipments ADD COLUMN IF NOT EXISTS transport TEXT;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint
                 WHERE conname = 'warehouse_planned_shipments_appointment_check') THEN
    ALTER TABLE warehouse_planned_shipments
      ADD CONSTRAINT warehouse_planned_shipments_appointment_check
      CHECK (appointment_date IS NULL OR dispatch_date IS NULL OR appointment_date >= dispatch_date);
  END IF;
END $$;

-- Backfill consignments logged before 010.
UPDATE warehouse_planned_shipments SET transport = CASE
    WHEN destination ILIKE '%amazon%'                                        THEN 'Amazon pickup'
    WHEN destination ~* 'e-?shop' AND destination ~* 'gurgaon|gurugram'      THEN 'Dinesh'
    WHEN destination ~* 'e-?shop' AND destination ILIKE '%mumbai%'           THEN 'Safe Express'
    WHEN destination ILIKE '%blinkit%' AND destination ILIKE '%faridabad%'   THEN 'Dinesh'
    WHEN destination ILIKE '%blinkit%'                                       THEN 'Safe Express'
  END
WHERE transport IS NULL
  AND status IN ('scheduled', 'dispatched');

-- New parameter changes the signature: drop 009's version (see 009 for why).
DROP FUNCTION IF EXISTS warehouse_save_consignment(
  BIGINT, TEXT, TEXT, TEXT, TEXT, INTEGER, JSONB, JSONB, TEXT[], TEXT, TEXT, TEXT);

-- Same as 009, plus p_transport.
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
  hdr        RECORD;
  cid        BIGINT;
  was_live   BOOLEAN := false;   -- already holds stock (scheduled / dispatched)
  was_sent   BOOLEAN := false;   -- already dispatched
  prev_date  DATE;
  v_date     DATE;
  v_future   BOOLEAN;
  v_status   TEXT;
  v_appt     DATE;
  v_conf     TEXT;
  prev_conf  TEXT;
  v_transport TEXT;
  prev_transport TEXT;
  ts         TIMESTAMPTZ;
  remark     TEXT;
  written    INTEGER;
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
    was_sent  := hdr.status = 'dispatched';
    was_live  := hdr.status IN ('dispatched', 'scheduled')
                 OR EXISTS (SELECT 1 FROM warehouse_entries WHERE consignment_id = p_id);
    prev_date := hdr.dispatch_date;
    prev_conf := hdr.confirmation;
    prev_transport := hdr.transport;
  END IF;

  v_date   := COALESCE(NULLIF(p_dispatch_date, '')::date, prev_date, _warehouse_today());
  v_future := v_date > _warehouse_today();
  v_status := CASE WHEN v_future THEN 'scheduled' ELSE 'dispatched' END;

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

  IF was_sent AND v_future THEN
    RAISE EXCEPTION 'Consignment #% has already been dispatched, so its date can''t be in the future.', p_id;
  END IF;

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

  -- First deduction: dated on the dispatch date if that is past, else now.
  -- Corrections: dated when they were made.
  IF was_live THEN
    ts := now();
    remark := 'Consignment #' || cid || ' edited';
  ELSE
    ts := _warehouse_build_ts(LEAST(v_date, _warehouse_today())::text);
    remark := 'Consignment #' || cid
              || CASE WHEN v_future THEN ' · ships ' || to_char(v_date, 'FMDD Mon') ELSE '' END
              || COALESCE(' · ' || NULLIF(p_reference, ''), '')
              || COALESCE(' · ' || NULLIF(p_notes, ''), '');
  END IF;

  written := _warehouse_apply_consignment_delta(
    cid, p_deductions, p_destination, remark, ts,
    CASE WHEN was_live THEN '{}'::TEXT[] ELSE p_image_urls END);

  RETURN jsonb_build_object('id', cid, 'status', v_status, 'dispatch_date', v_date,
                            'appointment_date', v_appt, 'confirmation', v_conf, 'transport', v_transport,
                            'entries_written', written, 'edited', was_live,
                            'short', _warehouse_shortages(p_deductions));
END;
$$;

REVOKE EXECUTE ON FUNCTION warehouse_save_consignment(BIGINT,TEXT,TEXT,TEXT,TEXT,INTEGER,JSONB,JSONB,TEXT[],TEXT,TEXT,TEXT,TEXT)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION warehouse_save_consignment(BIGINT,TEXT,TEXT,TEXT,TEXT,INTEGER,JSONB,JSONB,TEXT[],TEXT,TEXT,TEXT,TEXT)
  TO authenticated, service_role;
