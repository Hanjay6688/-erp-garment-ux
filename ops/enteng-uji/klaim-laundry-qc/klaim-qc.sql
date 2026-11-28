-- Damage noticed after receipt is a separate physical source. Each claim
-- identifies the posted QC case and the receipt that supplied its pieces.
alter table erp.laundry_claims
  add column source_qc_bs_case_id uuid references erp.bs_cases(id),
  add constraint laundry_claim_qc_damage_only check (
    source_qc_bs_case_id is null or
    (claim_type='DAMAGE' and receipt_line_id is not null and delivery_id is not null)
  );
create index laundry_claims_qc_damage_case on erp.laundry_claims(source_qc_bs_case_id)
  where source_qc_bs_case_id is not null;

create function erp.laundry_qc_damage_sources_v1(p_case uuid)
returns table (
  bs_case_id uuid, bs_number text, inspection_id uuid, inspection_number text,
  receipt_line_id uuid, receipt_id uuid, receipt_number text, delivery_id uuid, delivery_number text,
  vendor_id uuid, vendor_name text, po_number text, sku text, physical_at timestamptz, qty_bs_qc integer
)
language sql stable security invoker set search_path=''
as $sources$
  select b.id,b.bs_number::text,q.id,q.inspection_number::text,
         rl.id,r.id,r.receipt_number::text,d.id,d.delivery_number::text,
         d.vendor_id,v.vendor_name::text,po.po_number::text,p.sku::text,q.physical_at,i.qty_bs_pcs
  from erp.bs_cases b
  join erp.qc_inspection_items i on i.id=b.qc_item_id
  join erp.qc_inspections q on q.id=i.inspection_id and q.status='POSTED'
  join erp.laundry_receipt_lines rl on rl.id=i.source_laundry_receipt_line_id
  join erp.laundry_receipts r on r.id=rl.receipt_id and r.status='POSTED'
  join erp.laundry_deliveries d on d.id=r.delivery_id and d.status in ('SENT','PARTIAL_RETURN','RETURNED','CLOSED')
  join erp.laundry_vendors v on v.id=d.vendor_id
  join erp.production_orders po on po.id=d.po_id and po.id=q.po_id
  join erp.products p on p.id=i.final_product_id
  where (p_case is null or b.id=p_case)
    and b.detected_at_stage='QC' and b.cause_source='LAUNDRY' and b.status<>'CANCELLED'
    and b.responsible_vendor_id=d.vendor_id and b.po_id=q.po_id
    and b.product_id=i.final_product_id and b.qty_pcs=i.qty_bs_pcs and i.qty_bs_pcs>0
    and b.bs_number='BS-QC-' || q.inspection_number || '-' || substr(i.id::text,1,8)
$sources$;

create function erp.check_qc_laundry_damage_claim_v1(p erp.laundry_claims)
returns uuid language plpgsql volatile security invoker set search_path=''
as $check$
declare
  source_ record;
  inspection_ uuid;
  used_ bigint;
begin
  if p.claim_type<>'DAMAGE' or p.receipt_line_id is null then
    raise exception 'Klaim dari BS QC memerlukan jenis DAMAGE dan baris penerimaan sumber';
  end if;
  if p.status='REJECTED' then return p.delivery_id; end if;
  select i.inspection_id into inspection_ from erp.bs_cases b
    join erp.qc_inspection_items i on i.id=b.qc_item_id where b.id=p.source_qc_bs_case_id;
  -- The native QC reversal locks the inspection first, then its BS cases.
  -- Taking the case row also serializes claims with reclassification and other claims.
  perform 1 from erp.qc_inspections where id=inspection_ for update;
  perform 1 from erp.bs_cases where id=p.source_qc_bs_case_id for update;
  perform 1 from erp.laundry_receipts r join erp.laundry_receipt_lines l on l.receipt_id=r.id
    where l.id=p.receipt_line_id for update of r,l;
  select * into source_ from erp.laundry_qc_damage_sources_v1(p.source_qc_bs_case_id);
  if not found then raise exception 'BS QC belum dikonfirmasi sebagai tanggung jawab laundry pada sumber yang sah'; end if;
  perform 1 from erp.laundry_deliveries where id=source_.delivery_id for update;
  if p.vendor_id is distinct from source_.vendor_id or p.receipt_line_id is distinct from source_.receipt_line_id
     or (p.delivery_id is not null and p.delivery_id is distinct from source_.delivery_id)
  then raise exception 'Vendor, kiriman, dan baris penerimaan harus sesuai dengan BS QC'; end if;
  if p.opened_at<source_.physical_at then raise exception 'Klaim tidak boleh mendahului pemeriksaan QC sumber'; end if;
  select coalesce(sum(c.qty_claimed),0) into used_
    from erp.laundry_claims c where c.source_qc_bs_case_id=p.source_qc_bs_case_id
      and c.id<>p.id and c.status<>'REJECTED';
  if used_+p.qty_claimed>source_.qty_bs_qc then
    raise exception 'Klaim melebihi BS QC. BS %, sudah diklaim %, diminta %',source_.qty_bs_qc,used_,p.qty_claimed;
  end if;
  return source_.delivery_id;
end
$check$;

create function erp.keep_claimed_qc_damage_source_v1()
returns trigger language plpgsql security invoker set search_path=''
as $source_guard$
declare
  vendor_ uuid;
begin
  if tg_table_name='qc_inspections' then
    if old.status='POSTED' and (tg_op='DELETE' or new.status<>'POSTED') and exists (
      select from erp.qc_inspection_items i join erp.bs_cases b on b.qc_item_id=i.id
      join erp.laundry_claims c on c.source_qc_bs_case_id=b.id
      where i.inspection_id=old.id and c.status<>'REJECTED'
    ) then raise exception 'Selesaikan pembalikan klaim laundry sebelum membalik QC sumber'; end if;
  else
    if tg_op='UPDATE' and new.qc_item_id is not null and new.detected_at_stage='QC' and new.cause_source='LAUNDRY'
      and (new.cause_source is distinct from old.cause_source
           or new.responsible_vendor_id is distinct from old.responsible_vendor_id) then
      select d.vendor_id into vendor_ from erp.qc_inspection_items i
        join erp.laundry_receipt_lines l on l.id=i.source_laundry_receipt_line_id
        join erp.laundry_receipts r on r.id=l.receipt_id join erp.laundry_deliveries d on d.id=r.delivery_id
        where i.id=new.qc_item_id;
      if found and vendor_ is distinct from new.responsible_vendor_id then
        raise exception 'Vendor penanggung jawab BS harus sama dengan laundry asal barang QC';
      end if;
    end if;
    if (tg_op='DELETE' or new.status='CANCELLED' or
      row(new.qc_item_id,new.bs_number,new.detected_at_stage,new.cause_source,new.responsible_vendor_id,new.product_id,new.po_id,new.qty_pcs)
      is distinct from row(old.qc_item_id,old.bs_number,old.detected_at_stage,old.cause_source,old.responsible_vendor_id,old.product_id,old.po_id,old.qty_pcs))
      and exists (select from erp.laundry_claims c where c.source_qc_bs_case_id=old.id and c.status<>'REJECTED')
    then raise exception 'Selesaikan pembalikan klaim laundry sebelum mengubah BS QC sumber'; end if;
  end if;
  if tg_op='DELETE' then return old; end if;
  return new;
end
$source_guard$;
revoke all on function erp.laundry_qc_damage_sources_v1(uuid),
  erp.check_qc_laundry_damage_claim_v1(erp.laundry_claims),
  erp.keep_claimed_qc_damage_source_v1() from public,anon,authenticated,service_role;
create trigger guard_claimed_qc_damage_case before update of qc_item_id,bs_number,detected_at_stage,cause_source,
  responsible_vendor_id,product_id,po_id,qty_pcs,status or delete on erp.bs_cases
  for each row execute function erp.keep_claimed_qc_damage_source_v1();
create trigger guard_claimed_qc_damage_inspection before update of status or delete on erp.qc_inspections
  for each row execute function erp.keep_claimed_qc_damage_source_v1();

do $native_patch$
declare
  target_ regprocedure := 'erp.save_laundry_claim_v2(jsonb,uuid,bigint)'::regprocedure;
  source_ text := pg_get_functiondef(target_);
  before_ text;
  after_ text;
begin
  if encode(sha256(convert_to(source_,'UTF8')),'hex')<>'6c92d7a8c52fda208d82440d3dc018b4c042cbd17e8294cdb9290046087c4936'
     or (select proowner from pg_proc where oid=target_)<>'postgres'::regrole
  then raise exception 'Unexpected native predecessor: %',target_; end if;
  before_:=$fragment$'qty_claimed','claim_type'$fragment$;
  after_:=$fragment$'source_qc_bs_case_id','qty_claimed','claim_type'$fragment$;
  if length(source_)-length(replace(source_,before_,''))<>2*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  before_:=$fragment$'receipt_line_id','qty_claimed',
$fragment$;
  after_:=$fragment$'receipt_line_id','source_qc_bs_case_id','qty_claimed',
$fragment$;
  if length(source_)-length(replace(source_,before_,''))<>1*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  before_:=$fragment$qty_claimed,claim_type,
      compensation_amount$fragment$;
  after_:=$fragment$source_qc_bs_case_id,qty_claimed,claim_type,
      compensation_amount$fragment$;
  if length(source_)-length(replace(source_,before_,''))<>1*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  before_:=$fragment$(p_payload->>'qty_claimed')::integer,v_claim_type,$fragment$;
  after_:=$fragment$nullif(p_payload->>'source_qc_bs_case_id','')::uuid,(p_payload->>'qty_claimed')::integer,v_claim_type,$fragment$;
  if length(source_)-length(replace(source_,before_,''))<>1*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  before_:=$fragment$      qty_claimed=case$fragment$;
  after_:=$fragment$      source_qc_bs_case_id=case when p_payload?'source_qc_bs_case_id'
        then nullif(p_payload->>'source_qc_bs_case_id','')::uuid else v_claim.source_qc_bs_case_id end,
      qty_claimed=case$fragment$;
  if length(source_)-length(replace(source_,before_,''))<>1*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  before_:=$fragment$  return erp._idempotency_complete($fragment$;
  after_:=$fragment$  if v_claim.source_qc_bs_case_id is not null then
    v_response:=v_response||jsonb_build_object('source_qc_bs_case_id',v_claim.source_qc_bs_case_id);
  end if;
  return erp._idempotency_complete($fragment$;
  if length(source_)-length(replace(source_,before_,''))<>1*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  execute source_;
end $native_patch$;

do $native_patch$
declare
  target_ regprocedure := 'erp.validate_laundry_claim_lineage()'::regprocedure;
  source_ text := pg_get_functiondef(target_);
  before_ text;
  after_ text;
begin
  if encode(sha256(convert_to(source_,'UTF8')),'hex')<>'e48735b23a34dc6d78b5d16397361fdbf37d0aa0b098aa489ce54e58323f0d40'
     or (select proowner from pg_proc where oid=target_)<>'postgres'::regrole
  then raise exception 'Unexpected native predecessor: %',target_; end if;
  before_:=$fragment$  if new.claim_type not in$fragment$;
  after_:=$fragment$  if new.source_qc_bs_case_id is not null then
    new.delivery_id:=erp.check_qc_laundry_damage_claim_v1(new);
    return new;
  end if;
  if new.claim_type not in$fragment$;
  if length(source_)-length(replace(source_,before_,''))<>1*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  before_:=$fragment$and lc.claim_type='DAMAGE' and lc.status<>'REJECTED'$fragment$;
  after_:=$fragment$and lc.claim_type='DAMAGE' and lc.source_qc_bs_case_id is null and lc.status<>'REJECTED'$fragment$;
  if length(source_)-length(replace(source_,before_,''))<>1*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  execute source_;
end $native_patch$;

do $native_patch$
declare
  target_ regprocedure := 'erp.guard_laundry_claim_capacity_on_resolution()'::regprocedure;
  source_ text := pg_get_functiondef(target_);
  before_ text;
  after_ text;
begin
  if encode(sha256(convert_to(source_,'UTF8')),'hex')<>'b02b6d262a0f9dae74af1e7a517677296b0aa2206a28e22ef48327c0dda56654'
     or (select proowner from pg_proc where oid=target_)<>'postgres'::regrole
  then raise exception 'Unexpected native predecessor: %',target_; end if;
  before_:=$fragment$    if new.claim_type in('MISSING','STUCK') then$fragment$;
  after_:=$fragment$    if new.source_qc_bs_case_id is not null then
      perform erp.check_qc_laundry_damage_claim_v1(new);
      return new;
    end if;
    if new.claim_type in('MISSING','STUCK') then$fragment$;
  if length(source_)-length(replace(source_,before_,''))<>1*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  before_:=$fragment$and lc.claim_type='DAMAGE'$fragment$;
  after_:=$fragment$and lc.claim_type='DAMAGE' and lc.source_qc_bs_case_id is null$fragment$;
  if length(source_)-length(replace(source_,before_,''))<>1*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  execute source_;
end $native_patch$;

do $native_patch$
declare
  target_ regprocedure := 'erp.run_v263b_laundry_bs_integrity_checks()'::regprocedure;
  source_ text := pg_get_functiondef(target_);
  before_ text;
  after_ text;
begin
  if encode(sha256(convert_to(source_,'UTF8')),'hex')<>'de09cb3b387060052ae0ccfbc6c86a2d0e36c8458e5a948f3ea9c39eaea5c60f'
     or (select proowner from pg_proc where oid=target_)<>'postgres'::regrole
  then raise exception 'Unexpected native predecessor: %',target_; end if;
  before_:=$fragment$    and (b.product_id is null or$fragment$;
  after_:=$fragment$    and not exists (select from erp.laundry_qc_damage_sources_v1(b.id) s)
    and (b.product_id is null or$fragment$;
  if length(source_)-length(replace(source_,before_,''))<>1*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  execute source_;
end $native_patch$;

do $native_patch$
declare
  target_ regprocedure := 'erp.guard_bs_resolution_claim_state_v2619c()'::regprocedure;
  source_ text := pg_get_functiondef(target_);
  before_ text;
  after_ text;
begin
  if encode(sha256(convert_to(source_,'UTF8')),'hex')<>'1187d778d8af3c39efaf5482bcd71e171ee05089daa3ef5967615178ff33732d'
     or (select proowner from pg_proc where oid=target_)<>'postgres'::regrole
  then raise exception 'Unexpected native predecessor: %',target_; end if;
  before_:=$fragment$  v_status text;$fragment$;
  after_:=$fragment$  v_status text;
  v_qc_case uuid;
  v_claim_type text;$fragment$;
  if length(source_)-length(replace(source_,before_,''))<>1*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  before_:=$fragment$select c.status into v_status$fragment$;
  after_:=$fragment$select c.status,c.source_qc_bs_case_id,c.claim_type into v_status,v_qc_case,v_claim_type$fragment$;
  if length(source_)-length(replace(source_,before_,''))<>1*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  before_:=$fragment$    if v_status is distinct$fragment$;
  after_:=$fragment$    if (v_qc_case is not null and v_qc_case is distinct from new.bs_case_id)
      or (v_claim_type='DAMAGE' and v_qc_case is null and exists (
        select from erp.bs_cases b where b.id=new.bs_case_id and b.detected_at_stage='QC' and b.qc_item_id is not null)) then
      raise exception 'Kompensasi klaim QC harus dialokasikan ke kasus BS sumbernya';
    end if;
    if v_status is distinct$fragment$;
  if length(source_)-length(replace(source_,before_,''))<>1*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  execute source_;
end $native_patch$;

do $native_patch$
declare
  target_ regprocedure := 'erp.get_bs_resolution_workspace_v1(text,text,uuid,text,integer,integer)'::regprocedure;
  source_ text := pg_get_functiondef(target_);
  before_ text;
  after_ text;
begin
  if encode(sha256(convert_to(source_,'UTF8')),'hex')<>'35f925b3c4765bd7656aed37b27a1a827750da72522e8cc03a9394bb3626195a'
     or (select proowner from pg_proc where oid=target_)<>'postgres'::regrole
  then raise exception 'Unexpected native predecessor: %',target_; end if;
  before_:=$fragment$where c.receipt_line_id=rl.id and c.claim_type='DAMAGE'$fragment$;
  after_:=$fragment$where c.receipt_line_id=rl.id and c.claim_type='DAMAGE' and c.source_qc_bs_case_id is null$fragment$;
  if length(source_)-length(replace(source_,before_,''))<>2*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  before_:=$fragment$      'settled_claims',coalesce$fragment$;
  after_:=$fragment$      'laundry_qc_damage_sources',coalesce((
        select jsonb_agg(to_jsonb(s)||jsonb_build_object('qty_claimable_pcs',s.qty_bs_qc-u.claimed)
                         order by s.physical_at desc,s.bs_number,s.bs_case_id)
        from erp.laundry_qc_damage_sources_v1(null) s
        cross join lateral (select coalesce(sum(c.qty_claimed),0) claimed
          from erp.laundry_claims c where c.source_qc_bs_case_id=s.bs_case_id and c.status<>'REJECTED') u
        where s.qty_bs_qc>u.claimed),'[]'::jsonb),
      'settled_claims',coalesce$fragment$;
  if length(source_)-length(replace(source_,before_,''))<>1*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  before_:=$fragment$'receipt_line_id',s.receipt_line_id,'qty_claimed'$fragment$;
  after_:=$fragment$'receipt_line_id',s.receipt_line_id,'source_qc_bs_case_id',s.source_qc_bs_case_id,'qty_claimed'$fragment$;
  if length(source_)-length(replace(source_,before_,''))<>1*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  before_:=$fragment$c.receipt_line_id,c.qty_claimed,c.compensation_amount,c.resolved_at,$fragment$;
  after_:=$fragment$c.receipt_line_id,c.source_qc_bs_case_id,c.qty_claimed,c.compensation_amount,c.resolved_at,$fragment$;
  if length(source_)-length(replace(source_,before_,''))<>1*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  before_:=$fragment$      'legacy_reference',x.legacy_reference,'notes',x.notes,$fragment$;
  after_:=$fragment$      'source_qc_bs_case_id',(select c.source_qc_bs_case_id from erp.laundry_claims c
        where x.kind='LAUNDRY_CLAIM' and c.id=x.id),
      'legacy_reference',x.legacy_reference,'notes',x.notes,$fragment$;
  if length(source_)-length(replace(source_,before_,''))<>1*length(before_) then
    raise exception 'Unexpected text in %: %',target_,left(before_,80); end if;
  source_:=replace(source_,before_,after_);
  execute source_;
end $native_patch$;
drop trigger trg_validate_laundry_claim_lineage on erp.laundry_claims;
create trigger trg_validate_laundry_claim_lineage before insert or update of
  vendor_id,delivery_id,receipt_line_id,source_qc_bs_case_id,opened_at,qty_claimed,claim_type,status
  on erp.laundry_claims for each row execute function erp.validate_laundry_claim_lineage();
