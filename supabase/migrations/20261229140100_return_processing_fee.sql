begin;

create or replace function public.create_return_record(p_id text, p_record jsonb)
returns text language plpgsql security definer set search_path = '' as $$
declare
  new_id text;
  charge_id text;
  client_key text;
  shipment_key text;
  return_tracking_key text;
begin
  client_key := p_record->>'clientId';
  shipment_key := p_record->>'shipmentId';
  return_tracking_key := regexp_replace(upper(coalesce(p_record->>'returnAwb','')), '[^A-Z0-9]', '', 'g');
  if auth.uid() is null or not public.can_manage_client(client_key) then
    raise exception 'Not authorized to record a return for this client.' using errcode = '42501';
  end if;
  perform 1 from public.shipments s where s.id = shipment_key and s.client_id = client_key for update;
  if not found then raise exception 'Choose an order belonging to this client.' using errcode = '22023'; end if;
  select id into new_id from public.returns where idempotency_key = p_id;
  if found then return new_id; end if;
  if exists (
    select 1 from public.returns r
    where r.shipment_id = shipment_key
      and regexp_replace(upper(coalesce(r.return_awb,'')), '[^A-Z0-9]', '', 'g') = return_tracking_key
  ) then
    raise exception 'A return with this shipment and return tracking ID is already recorded.' using errcode = '23505';
  end if;
  insert into public.returns(id,client_id,shipment_id,order_number,awb,return_awb,product_name,quantity,reason,condition,notes,evidence,shared_with_client,claim_status,claim_amount,idempotency_key,created_by)
  values (p_id,client_key,shipment_key,p_record->>'orderNumber',p_record->>'awb',nullif(p_record->>'returnAwb',''),coalesce(p_record->>'productName',''),greatest(1,coalesce((p_record->>'quantity')::integer,1)),coalesce(p_record->>'reason',''),coalesce(p_record->>'condition','quarantine'),coalesce(p_record->>'notes',''),coalesce(p_record->'evidence','[]'::jsonb),coalesce((p_record->>'sharedWithClient')::boolean,false),coalesce(p_record->>'claimStatus','not_raised'),coalesce((p_record->>'claimAmount')::numeric,0),p_id,auth.uid()::text)
  on conflict (idempotency_key) do nothing returning id into new_id;
  if new_id is null then return p_id; end if;

  update public.shipments set status = 'returned', updated_at = now() where id = shipment_key;
  insert into public.ledger_entries(
    id,client_id,shipment_id,order_number,type,amount,direction,
    payable_delta,receivable_delta,cash_delta,wallet_delta,
    description,reference,idempotency_key,created_by
  )
  values (
    gen_random_uuid()::text,client_key,shipment_key,p_record->>'orderNumber','return_charge',20,'out',
    -20,0,0,0,'Return processing fee deducted from client payout',
    p_record->>'awb',p_id || ':return-fee',auth.uid()::text
  )
  on conflict (idempotency_key) do nothing returning id into charge_id;
  if charge_id is not null then
    insert into public.client_balances(id,client_id,payable,receivable,cash,wallet_balance,updated_at)
    values (client_key,client_key,-20,0,0,0,now())
    on conflict (client_id) do update set
      payable = coalesce(public.client_balances.payable,0) + excluded.payable,
      updated_at = now();
  end if;
  return new_id;
end $$;

create or replace function public.delete_return_record(p_return_id text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  current_record public.returns%rowtype;
  fee_entry public.ledger_entries%rowtype;
begin
  if auth.uid() is null then
    raise exception 'Sign in before deleting a return record.' using errcode = '42501';
  end if;
  select * into current_record from public.returns where id = p_return_id for update;
  if not found then return; end if;
  if not public.can_manage_client(current_record.client_id) then
    raise exception 'Not authorized to delete this return record.' using errcode = '42501';
  end if;

  select * into fee_entry
  from public.ledger_entries
  where idempotency_key = p_return_id || ':return-fee'
  for update;
  if found then
    insert into public.client_balances(id,client_id,payable,receivable,cash,wallet_balance,updated_at)
    values (
      current_record.client_id,current_record.client_id,
      -coalesce(fee_entry.payable_delta,0),-coalesce(fee_entry.receivable_delta,0),
      -coalesce(fee_entry.cash_delta,0),-coalesce(fee_entry.wallet_delta,0),now()
    )
    on conflict (client_id) do update set
      payable = coalesce(public.client_balances.payable,0) + excluded.payable,
      receivable = coalesce(public.client_balances.receivable,0) + excluded.receivable,
      cash = coalesce(public.client_balances.cash,0) + excluded.cash,
      wallet_balance = coalesce(public.client_balances.wallet_balance,0) + excluded.wallet_balance,
      updated_at = now();
    delete from public.ledger_entries where id = fee_entry.id;
  end if;
  delete from public.returns where id = p_return_id;
end $$;

revoke all on function public.create_return_record(text,jsonb) from public, anon;
revoke all on function public.delete_return_record(text) from public, anon;
grant execute on function public.create_return_record(text,jsonb) to authenticated;
grant execute on function public.delete_return_record(text) to authenticated;

commit;
