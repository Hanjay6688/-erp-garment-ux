-- Only physical columns used by the claim and source triggers. Disposable PG17 instance.
create schema erp;
create role anon;
create role authenticated;
create role service_role;
create table erp.production_orders(id uuid primary key, po_number text);
create table erp.products(id uuid primary key, sku text);
create table erp.laundry_vendors(id uuid primary key, vendor_name text);
create table erp.laundry_deliveries(id uuid primary key, vendor_id uuid, po_id uuid,
  delivery_number text, physical_at timestamptz, status text);
create table erp.laundry_delivery_lines(id uuid primary key, delivery_id uuid, qty_sent_pcs integer);
create table erp.laundry_receipts(id uuid primary key, delivery_id uuid, receipt_number text,
  physical_at timestamptz, status text);
create table erp.laundry_receipt_lines(id uuid primary key, receipt_id uuid, qty_good_received integer, qty_bs_laundry integer);
create table erp.qc_inspections(id uuid primary key, po_id uuid, inspection_number text,
  physical_at timestamptz, status text);
create table erp.qc_inspection_items(id uuid primary key, inspection_id uuid,
  source_laundry_receipt_line_id uuid, final_product_id uuid, qty_bs_pcs integer);
create table erp.bs_cases(id uuid primary key, bs_number text, qc_item_id uuid, po_id uuid, product_id uuid, qty_pcs integer,
  detected_at_stage text, cause_source text, responsible_vendor_id uuid, status text);
create table erp.laundry_claims(id uuid primary key default gen_random_uuid(), claim_type text, vendor_id uuid,
  delivery_id uuid, receipt_line_id uuid, opened_at timestamptz, qty_claimed integer, status text);

-- Native release 167. The production patch verifies its complete pg_get_functiondef hash before editing it.
CREATE OR REPLACE FUNCTION erp.validate_laundry_claim_lineage()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  v_delivery_vendor uuid;
  v_delivery_status text;
  v_delivery_at timestamptz;
  v_line_delivery uuid;
  v_receipt_status text;
  v_receipt_at timestamptz;
  v_bs bigint;
  v_sent bigint;
  v_returned bigint;
  v_other_claimed bigint;
begin
  if new.claim_type not in('MISSING','STUCK','DAMAGE') then
    raise exception 'Laundry claim type must be MISSING, STUCK, or DAMAGE';
  end if;
  if new.claim_type='DAMAGE' then
    if new.receipt_line_id is null then
      raise exception 'Laundry DAMAGE claim must reference the posted receipt line where BS returned';
    end if;
    -- Receipt first, delivery second. Receipt posting/reversal uses the same
    -- order so a concurrent claim cannot validate against a state being reversed.
    select lr.delivery_id,lr.status::text,lr.physical_at,lrl.qty_bs_laundry
      into v_line_delivery,v_receipt_status,v_receipt_at,v_bs
    from erp.laundry_receipt_lines lrl
    join erp.laundry_receipts lr on lr.id=lrl.receipt_id
    where lrl.id=new.receipt_line_id
    for update of lr,lrl;
    if not found then raise exception 'Laundry DAMAGE receipt line not found'; end if;
    if new.delivery_id is null then new.delivery_id:=v_line_delivery; end if;
  elsif new.delivery_id is null then
    raise exception 'Laundry MISSING/STUCK claim requires an authoritative delivery';
  end if;

  select ld.vendor_id,ld.status::text,ld.physical_at
    into v_delivery_vendor,v_delivery_status,v_delivery_at
  from erp.laundry_deliveries ld where ld.id=new.delivery_id for update;
  if not found then raise exception 'Laundry delivery not found'; end if;
  if v_delivery_status not in('SENT','PARTIAL_RETURN','RETURNED','CLOSED') then
    raise exception 'Laundry claim requires a sent authoritative delivery; current status %',v_delivery_status;
  end if;
  if new.vendor_id is distinct from v_delivery_vendor then
    raise exception 'Laundry claim vendor must match delivery vendor';
  end if;
  if new.opened_at<v_delivery_at then
    raise exception 'Laundry claim cannot predate its physical delivery';
  end if;

  if new.claim_type in('MISSING','STUCK') then
    if new.receipt_line_id is not null then
      raise exception 'Laundry MISSING/STUCK claim must reference the delivery, not a receipt line';
    end if;
    if new.status<>'REJECTED' then
      select coalesce(sum(ldl.qty_sent_pcs),0)::bigint into v_sent
      from erp.laundry_delivery_lines ldl where ldl.delivery_id=new.delivery_id;
      select coalesce(sum(lrl.qty_good_received+lrl.qty_bs_laundry),0)::bigint into v_returned
      from erp.laundry_receipt_lines lrl
      join erp.laundry_receipts lr on lr.id=lrl.receipt_id
      where lr.delivery_id=new.delivery_id and lr.status='POSTED';
      select coalesce(sum(lc.qty_claimed),0)::bigint into v_other_claimed
      from erp.laundry_claims lc
      where lc.delivery_id=new.delivery_id and lc.id<>new.id
        and lc.claim_type in('MISSING','STUCK') and lc.status<>'REJECTED';
      if v_other_claimed+new.qty_claimed>greatest(v_sent-v_returned,0) then
        raise exception 'Laundry MISSING/STUCK conservation failed. Sent %, returned %, other active claims %, requested %',
          v_sent,v_returned,v_other_claimed,new.qty_claimed;
      end if;
    end if;
  else
    if v_line_delivery is distinct from new.delivery_id then
      raise exception 'Laundry DAMAGE receipt line does not belong to delivery';
    end if;
    if v_receipt_status<>'POSTED' then
      raise exception 'Laundry DAMAGE claim requires a POSTED receipt; current status %',v_receipt_status;
    end if;
    if new.opened_at<v_receipt_at then
      raise exception 'Laundry DAMAGE claim cannot predate its physical receipt';
    end if;
    if new.status<>'REJECTED' then
      select coalesce(sum(lc.qty_claimed),0)::bigint into v_other_claimed
      from erp.laundry_claims lc
      where lc.receipt_line_id=new.receipt_line_id and lc.id<>new.id
        and lc.claim_type='DAMAGE' and lc.status<>'REJECTED';
      if v_other_claimed+new.qty_claimed>coalesce(v_bs,0) then
        raise exception 'Laundry DAMAGE conservation failed. Posted BS %, other active claims %, requested %',
          coalesce(v_bs,0),v_other_claimed,new.qty_claimed;
      end if;
    end if;
  end if;
  return new;
end
$function$
;
create trigger trg_validate_laundry_claim_lineage before insert or update on erp.laundry_claims
  for each row execute function erp.validate_laundry_claim_lineage();
