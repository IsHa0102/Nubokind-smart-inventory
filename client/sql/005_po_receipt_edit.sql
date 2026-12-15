-- Edit or delete a recorded PO delivery (15 Dec 2026).
-- Run once in the Supabase SQL Editor (after 004). Safe to re-run.
--
-- A delivery typed wrong (150 instead of 15, wrong day) could not be fixed:
-- the receipt row, purchase_orders.quantity_received and the stock it added
-- were all locked in. Now:
--
--   update_purchase_order_receipt(id, qty, day, notes)
--       changes the receipt AND its warehouse_entries row in place, and moves
--       warehouse_products.stock by the difference. Editing the entry (rather
--       than adding a correction entry) keeps History showing one delivery
--       with the right number, and keeps the sheet reconciliation honest:
--       it dates movements by entry created_at, so the entry moves with the
--       receipt's day.
--   delete_purchase_order_receipt(id)
--       removes the receipt and its entry and takes the units back off stock.
--
-- Both recompute quantity_received from the receipts that remain, then fix
-- the order's status:
--   - an open order whose total now reaches the order closes ('received');
--   - a closed order whose total drops below the order reopens ('ordered'),
--     but ONLY if it had closed because it was complete. An order someone
--     closed short on purpose (total was already below the order) stays closed.
--
-- Stock is taken back exactly, even if that leaves it below zero (the goods
-- may already have gone out on a consignment; since 007 stock can go negative).
-- warehouse_delete_entry's GREATEST(0, …) would silently lose units here.
--
-- warehouse_delete_entry now refuses an entry that belongs to a PO delivery:
-- deleting it from History reversed the stock but left the receipt counted,
-- so "received" on the PO stopped matching the shelf.

create or replace function _po_apply_receipt_totals(p_order_id bigint, p_before integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  po        purchase_orders%rowtype;
  new_total integer;
  new_status text;
begin
  select * into po from purchase_orders where id = p_order_id for update;

  select coalesce(sum(quantity), 0)::integer into new_total
    from purchase_order_receipts where purchase_order_id = p_order_id;

  new_status := po.status;
  if po.status <> 'received' and new_total >= po.quantity_ordered then
    new_status := 'received';
  elsif po.status = 'received' and new_total < po.quantity_ordered
        and p_before >= po.quantity_ordered then
    new_status := 'ordered';
  end if;

  update purchase_orders
     set quantity_received = new_total,
         status            = new_status,
         updated_at        = now()
   where id = p_order_id;

  return jsonb_build_object(
    'id', po.id, 'quantity_ordered', po.quantity_ordered,
    'quantity_received', new_total, 'status', new_status,
    'remaining', case when new_status = 'received' then 0
                      else greatest(po.quantity_ordered - new_total, 0) end);
end $$;

create or replace function update_purchase_order_receipt(
  p_receipt_id  bigint,
  p_quantity    integer,
  p_received_on date,
  p_notes       text default null
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  r      purchase_order_receipts%rowtype;
  po     purchase_orders%rowtype;
  e      warehouse_entries%rowtype;
  delta  integer;
begin
  select * into r from purchase_order_receipts where id = p_receipt_id for update;
  if not found then raise exception 'Delivery % not found.', p_receipt_id; end if;
  select * into po from purchase_orders where id = r.purchase_order_id for update;

  if p_quantity is null or p_quantity <= 0 then
    raise exception 'Units must be more than zero. To remove the delivery, delete it.';
  end if;
  if p_received_on is null then raise exception 'Pick the day it arrived.'; end if;
  if p_received_on > current_date then
    raise exception 'Received date cannot be in the future.';
  end if;

  select * into e from warehouse_entries where id = r.warehouse_entry_id for update;
  if not found then
    raise exception 'The stock entry for this delivery is missing, so it cannot be edited safely.';
  end if;

  delta := p_quantity - r.quantity;

  if delta <> 0 then
    update warehouse_products set stock = stock + delta where id = e.product_id;
  end if;

  update warehouse_entries
     set quantity    = p_quantity,
         stock_after = case when stock_before is not null and stock_after is not null
                            then stock_before + p_quantity else stock_after end,
         created_at  = case when r.received_on = p_received_on then created_at
                            else _warehouse_build_ts(to_char(p_received_on, 'YYYY-MM-DD')) end,
         remarks     = format('PO #%s: %s received (edited)', po.id, p_quantity)
   where id = e.id;

  update purchase_order_receipts
     set quantity    = p_quantity,
         received_on = p_received_on,
         notes       = p_notes
   where id = r.id;

  return _po_apply_receipt_totals(po.id, po.quantity_received);
end $$;

create or replace function delete_purchase_order_receipt(p_receipt_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  r  purchase_order_receipts%rowtype;
  po purchase_orders%rowtype;
  e  warehouse_entries%rowtype;
begin
  select * into r from purchase_order_receipts where id = p_receipt_id for update;
  if not found then raise exception 'Delivery % not found.', p_receipt_id; end if;
  select * into po from purchase_orders where id = r.purchase_order_id for update;

  select * into e from warehouse_entries where id = r.warehouse_entry_id for update;
  delete from purchase_order_receipts where id = r.id;

  if e.id is not null then
    update warehouse_products set stock = stock - e.quantity where id = e.product_id;
    delete from warehouse_entries where id = e.id;
  end if;
  -- No entry (already removed some other way): its stock is already gone,
  -- so only the receipt goes.

  return _po_apply_receipt_totals(po.id, po.quantity_received);
end $$;

-- History's delete must not strand a PO receipt.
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
    update warehouse_products set stock = greatest(0, stock - entry.quantity) where id = entry.product_id;
  elsif entry.type = 'remove' then
    update warehouse_products set stock = stock + entry.quantity where id = entry.product_id;
  -- adjustment: cannot reliably reverse, leave stock unchanged
  end if;

  delete from warehouse_entries where id = p_entry_id;
end $$;

revoke all on function _po_apply_receipt_totals(bigint, integer) from public, anon, authenticated;
revoke all on function update_purchase_order_receipt(bigint, integer, date, text) from public, anon, authenticated;
revoke all on function delete_purchase_order_receipt(bigint) from public, anon, authenticated;
grant execute on function update_purchase_order_receipt(bigint, integer, date, text) to service_role;
grant execute on function delete_purchase_order_receipt(bigint) to service_role;
