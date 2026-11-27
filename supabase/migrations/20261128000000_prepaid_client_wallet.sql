alter table public.client_balances
  add column if not exists wallet_balance numeric(14,2) not null default 0;

alter table public.ledger_entries
  add column if not exists wallet_delta numeric(14,2) not null default 0;

create or replace function public.create_shipment_with_charge(p_id text, p_shipment jsonb, p_label jsonb)
returns text language plpgsql security definer set search_path = '' as $$
declare new_id text; client_key text; order_key text; normalized_awb text; amount_due numeric(14,2);
begin
  client_key := p_shipment->>'clientId';
  order_key := p_shipment->>'orderNumber';
  normalized_awb := upper(regexp_replace(coalesce(p_shipment->>'awb',''), '[[:space:]-]', '', 'g'));
  if auth.uid() is null or not public.can_manage_client(client_key) then raise exception 'Not authorized to create orders for this client.' using errcode = '42501'; end if;
  if p_id is null or coalesce(order_key,'') = '' or normalized_awb = '' then raise exception 'Order number and AWB are required.' using errcode = '22023'; end if;
  insert into public.shipments(id,client_id,client_name,order_number,sub_order_number,awb,courier,customer_name,customer_address,customer_phone,items,invoice_total,status,client_amount_posted,label_path,label_name,idempotency_key,created_by)
  values (p_id,client_key,p_shipment->>'clientName',order_key,nullif(p_shipment->>'subOrderNumber',''),p_shipment->>'awb',nullif(p_shipment->>'courier',''),coalesce(p_shipment->>'customerName',''),coalesce(p_shipment->>'customerAddress',''),nullif(p_shipment->>'customerPhone',''),coalesce(p_shipment->'items','[]'::jsonb),coalesce((p_shipment->>'invoiceTotal')::numeric,0),coalesce(nullif(p_shipment->>'status',''),'ready'),true,p_label->>'path',p_label->>'name',p_id,auth.uid()::text)
  on conflict (idempotency_key) do nothing returning id into new_id;
  if new_id is null then select id into new_id from public.shipments where idempotency_key = p_id; return new_id; end if;
  select coalesce(sum(greatest(0,coalesce((item->>'unitCost')::numeric,0)) * greatest(0,coalesce((item->>'quantity')::numeric,0))),0)
    into amount_due from jsonb_array_elements(coalesce(p_shipment->'items','[]'::jsonb)) item;
  if amount_due > 0 then
    insert into public.ledger_entries(id,client_id,shipment_id,order_number,type,amount,direction,wallet_delta,description,reference,idempotency_key,created_by)
    values (gen_random_uuid()::text,client_key,p_id,order_key,'shipment_charge',amount_due,'out',-amount_due,'Product amount deducted from wallet for label',p_shipment->>'awb',p_id,auth.uid()::text);
    insert into public.client_balances(id,client_id,wallet_balance,updated_at) values (client_key,client_key,-amount_due,now())
    on conflict (client_id) do update set wallet_balance = coalesce(public.client_balances.wallet_balance,0) + excluded.wallet_balance, updated_at = now();
  end if;
  return new_id;
end $$;

create or replace function public.update_shipment_details(p_shipment_id text, p_patch jsonb)
returns void language plpgsql security definer set search_path = '' as $$
declare
  current_row public.shipments%rowtype;
  next_items jsonb;
  new_amount numeric(14,2);
  current_wallet_charge numeric(14,2);
  current_receivable_charge numeric(14,2);
  wallet_delta_amount numeric(14,2);
  receivable_delta_amount numeric(14,2);
  legacy_receivable_mode boolean;
begin
  select * into current_row from public.shipments where id = p_shipment_id for update;
  if not found then raise exception 'Order not found.' using errcode = 'P0002'; end if;
  if not public.can_manage_client(current_row.client_id) then raise exception 'Not authorized to edit this order.' using errcode = '42501'; end if;
  next_items := coalesce(p_patch->'items', current_row.items);
  select coalesce(sum(greatest(0,coalesce((item->>'unitCost')::numeric,0)) * greatest(0,coalesce((item->>'quantity')::numeric,0))),0)
    into new_amount from jsonb_array_elements(next_items) item;
  select coalesce(sum(e.wallet_delta),0), coalesce(sum(e.receivable_delta),0)
    into current_wallet_charge, current_receivable_charge
    from public.ledger_entries e
    where e.shipment_id = p_shipment_id
      and (
        e.type = 'shipment_charge'
        or exists (
          select 1 from public.ledger_entries original
          where original.id = e.reversal_of and original.shipment_id = p_shipment_id and original.type = 'shipment_charge'
        )
      );
  select exists(
    select 1 from public.ledger_entries
    where shipment_id = p_shipment_id and type = 'shipment_charge'
      and wallet_delta = 0 and receivable_delta <> 0
  ) into legacy_receivable_mode;

  update public.shipments set order_number = coalesce(p_patch->>'orderNumber',order_number), sub_order_number = nullif(coalesce(p_patch->>'subOrderNumber',sub_order_number),''), courier = nullif(coalesce(p_patch->>'courier',courier),''), customer_name = coalesce(p_patch->>'customerName',customer_name), customer_address = coalesce(p_patch->>'customerAddress',customer_address), customer_phone = nullif(coalesce(p_patch->>'customerPhone',customer_phone),''), items = next_items, invoice_total = coalesce((p_patch->>'invoiceTotal')::numeric,invoice_total), status = coalesce(p_patch->>'status',status), updated_at = now() where id = p_shipment_id;

  if legacy_receivable_mode then
    receivable_delta_amount := new_amount - current_receivable_charge;
    wallet_delta_amount := 0;
  else
    receivable_delta_amount := 0;
    wallet_delta_amount := -new_amount - current_wallet_charge;
  end if;

  if receivable_delta_amount <> 0 or wallet_delta_amount <> 0 then
    insert into public.ledger_entries(id,client_id,shipment_id,order_number,type,amount,direction,receivable_delta,wallet_delta,description,reference,idempotency_key,created_by)
    values (
      gen_random_uuid()::text,current_row.client_id,p_shipment_id,coalesce(p_patch->>'orderNumber',current_row.order_number),'shipment_charge',
      abs(case when wallet_delta_amount <> 0 then wallet_delta_amount else receivable_delta_amount end),
      case when legacy_receivable_mode then case when receivable_delta_amount > 0 then 'in' else 'out' end when wallet_delta_amount < 0 then 'out' else 'in' end,
      receivable_delta_amount,wallet_delta_amount,'Shipment amount corrected',current_row.awb,gen_random_uuid()::text,auth.uid()::text
    );
    insert into public.client_balances(id,client_id,receivable,wallet_balance,updated_at)
    values (current_row.client_id,current_row.client_id,receivable_delta_amount,wallet_delta_amount,now())
    on conflict (client_id) do update set
      receivable = coalesce(public.client_balances.receivable,0) + excluded.receivable,
      wallet_balance = coalesce(public.client_balances.wallet_balance,0) + excluded.wallet_balance,
      updated_at = now();
  end if;
end $$;

create or replace function public.delete_shipment(p_shipment_id text)
returns void language plpgsql security definer set search_path = '' as $$
declare current_row public.shipments%rowtype; charge_receivable numeric(14,2); charge_wallet numeric(14,2);
begin
  select * into current_row from public.shipments where id = p_shipment_id for update;
  if not found then return; end if;
  if public.current_profile_role() <> 'admin' or not public.can_manage_client(current_row.client_id) then raise exception 'Only an administrator can remove an order.' using errcode = '42501'; end if;
  if exists (select 1 from public.returns r where r.shipment_id = p_shipment_id) or exists (select 1 from public.ledger_entries e where e.shipment_id = p_shipment_id and e.type <> 'shipment_charge') then
    raise exception 'This order has return or payment history. Keep it for the audit trail and change its status instead.' using errcode = '23503';
  end if;
  select coalesce(sum(receivable_delta),0), coalesce(sum(wallet_delta),0)
    into charge_receivable, charge_wallet from public.ledger_entries where shipment_id = p_shipment_id and type = 'shipment_charge';
  delete from public.ledger_entries where shipment_id = p_shipment_id;
  update public.client_balances set
    receivable = coalesce(receivable,0) - charge_receivable,
    wallet_balance = coalesce(wallet_balance,0) - charge_wallet,
    updated_at = now()
  where client_id = current_row.client_id;
  delete from public.shipments where id = p_shipment_id;
end $$;

drop function if exists public.record_ledger_entry(text,text,numeric,text,numeric,numeric,numeric,text,text,text,text);

create or replace function public.record_ledger_entry(
  p_client_id text, p_type text, p_amount numeric, p_direction text,
  p_payable_delta numeric, p_receivable_delta numeric, p_cash_delta numeric, p_wallet_delta numeric,
  p_description text, p_reference text, p_shipment_id text, p_idempotency_key text
) returns text language plpgsql security definer set search_path = '' as $$
declare new_id text;
begin
  if auth.uid() is null or public.current_profile_role() not in ('admin','staff') or not public.can_manage_client(p_client_id) then raise exception 'Not authorized to post money for this client.' using errcode = '42501'; end if;
  if p_amount is null or p_amount <= 0 or coalesce(p_idempotency_key,'') = '' or p_type not in ('settlement','product_cost','shipping','return_charge','claim_recovery','service_fee','client_payment','client_receipt','shipment_charge','wallet_credit','wallet_debit','adjustment') or p_direction not in ('in','out') or length(trim(coalesce(p_description,''))) = 0 then raise exception 'Invalid ledger entry.' using errcode = '22023'; end if;
  if p_type in ('wallet_credit','wallet_debit') and public.current_profile_role() <> 'admin' then raise exception 'Only an administrator can change a client wallet.' using errcode = '42501'; end if;
  if p_type = 'wallet_credit' and (p_wallet_delta <> p_amount or p_direction <> 'in' or coalesce(p_payable_delta,0) <> 0 or coalesce(p_receivable_delta,0) <> 0 or coalesce(p_cash_delta,0) not in (0,p_amount)) then raise exception 'Invalid wallet credit.' using errcode = '22023'; end if;
  if p_type = 'wallet_debit' and (p_wallet_delta <> -p_amount or p_direction <> 'out' or coalesce(p_payable_delta,0) <> 0 or coalesce(p_receivable_delta,0) <> 0 or coalesce(p_cash_delta,0) <> 0) then raise exception 'Invalid wallet debit.' using errcode = '22023'; end if;
  if p_type not in ('wallet_credit','wallet_debit') and coalesce(p_wallet_delta,0) <> 0 then raise exception 'Wallet changes must use a wallet entry.' using errcode = '22023'; end if;
  insert into public.ledger_entries(id,client_id,shipment_id,type,amount,direction,payable_delta,receivable_delta,cash_delta,wallet_delta,description,reference,idempotency_key,created_by)
  values (gen_random_uuid()::text,p_client_id,p_shipment_id,p_type,p_amount,p_direction,coalesce(p_payable_delta,0),coalesce(p_receivable_delta,0),coalesce(p_cash_delta,0),coalesce(p_wallet_delta,0),trim(p_description),nullif(trim(coalesce(p_reference,'')),''),p_idempotency_key,auth.uid()::text)
  on conflict (idempotency_key) do nothing returning id into new_id;
  if new_id is null then select id into new_id from public.ledger_entries where idempotency_key = p_idempotency_key; return new_id; end if;
  insert into public.client_balances(id,client_id,payable,receivable,cash,wallet_balance,updated_at)
  values (p_client_id,p_client_id,coalesce(p_payable_delta,0),coalesce(p_receivable_delta,0),coalesce(p_cash_delta,0),coalesce(p_wallet_delta,0),now())
  on conflict (client_id) do update set
    payable = coalesce(public.client_balances.payable,0) + excluded.payable,
    receivable = coalesce(public.client_balances.receivable,0) + excluded.receivable,
    cash = coalesce(public.client_balances.cash,0) + excluded.cash,
    wallet_balance = coalesce(public.client_balances.wallet_balance,0) + excluded.wallet_balance,
    updated_at = now();
  return new_id;
end $$;

create or replace function public.reverse_ledger_entry(p_entry_id text, p_idempotency_key text)
returns text language plpgsql security definer set search_path = '' as $$
declare original public.ledger_entries%rowtype; reversal_id text;
begin
  select * into original from public.ledger_entries where id = p_entry_id for update;
  if not found then raise exception 'Ledger entry not found.' using errcode = 'P0002'; end if;
  if public.current_profile_role() <> 'admin' or not public.can_manage_client(original.client_id) then raise exception 'Only an administrator can reverse a ledger entry.' using errcode = '42501'; end if;
  insert into public.ledger_entries(id,client_id,shipment_id,order_number,type,amount,direction,payable_delta,receivable_delta,cash_delta,wallet_delta,description,reference,idempotency_key,reversal_of,created_by)
  values (gen_random_uuid()::text,original.client_id,original.shipment_id,original.order_number,'adjustment',original.amount,case when original.direction = 'in' then 'out' else 'in' end,-original.payable_delta,-original.receivable_delta,-original.cash_delta,-original.wallet_delta,'Correction reversing entry ' || original.id,original.reference,p_idempotency_key,original.id,auth.uid()::text)
  on conflict (reversal_of) do nothing returning id into reversal_id;
  if reversal_id is null then select id into reversal_id from public.ledger_entries where reversal_of = original.id; return reversal_id; end if;
  insert into public.client_balances(id,client_id,payable,receivable,cash,wallet_balance,updated_at)
  values (original.client_id,original.client_id,-original.payable_delta,-original.receivable_delta,-original.cash_delta,-original.wallet_delta,now())
  on conflict (client_id) do update set
    payable = coalesce(public.client_balances.payable,0) - original.payable_delta,
    receivable = coalesce(public.client_balances.receivable,0) - original.receivable_delta,
    cash = coalesce(public.client_balances.cash,0) - original.cash_delta,
    wallet_balance = coalesce(public.client_balances.wallet_balance,0) - original.wallet_delta,
    updated_at = now();
  return reversal_id;
end $$;

revoke all on function public.create_shipment_with_charge(text,jsonb,jsonb) from public, anon;
revoke all on function public.update_shipment_details(text,jsonb) from public, anon;
revoke all on function public.delete_shipment(text) from public, anon;
revoke all on function public.record_ledger_entry(text,text,numeric,text,numeric,numeric,numeric,numeric,text,text,text,text) from public, anon;
revoke all on function public.reverse_ledger_entry(text,text) from public, anon;

grant execute on function public.create_shipment_with_charge(text,jsonb,jsonb) to authenticated;
grant execute on function public.update_shipment_details(text,jsonb) to authenticated;
grant execute on function public.delete_shipment(text) to authenticated;
grant execute on function public.record_ledger_entry(text,text,numeric,text,numeric,numeric,numeric,numeric,text,text,text,text) to authenticated;
grant execute on function public.reverse_ledger_entry(text,text) to authenticated;
