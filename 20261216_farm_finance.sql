-- Farm accounting fields on existing tables; no parallel transaction table.
-- Run after schema.sql. Safe to rerun.

alter table public.farms
  add column if not exists opening_cash_balance numeric(12,2) not null default 0;

do $$
begin
  if exists (
    select 1
    from public.farms
    where opening_cash_balance is null
      or opening_cash_balance::numeric<0
      or opening_cash_balance::numeric>9999999999.99
      or opening_cash_balance::numeric<>round(opening_cash_balance::numeric,2)
  ) then
    raise exception 'Opening cash values cannot be converted to NUMERIC(12,2) without changing existing farm data.';
  end if;
end $$;

alter table public.farms
  alter column opening_cash_balance type numeric(12,2)
    using opening_cash_balance::numeric(12,2),
  alter column opening_cash_balance set default 0,
  alter column opening_cash_balance set not null;

alter table public.finance_entries
  add column if not exists counterparty text,
  add column if not exists reference_number text,
  add column if not exists payment_status text not null default 'Pending',
  add column if not exists due_date date,
  add column if not exists notes text,
  add column if not exists amount_paid numeric(12,2) not null default 0,
  add column if not exists payment_history jsonb not null default '[]'::jsonb,
  add column if not exists accounting_class text not null default 'Operating';

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.farms'::regclass
      and conname='farms_opening_cash_balance_nonnegative'
  ) then
    alter table public.farms
      add constraint farms_opening_cash_balance_nonnegative
      check (opening_cash_balance>=0);
  end if;
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.finance_entries'::regclass
      and conname='finance_entries_payment_status_check'
  ) then
    alter table public.finance_entries
      add constraint finance_entries_payment_status_check
      check (payment_status in ('Paid','Pending','Partial'));
  end if;
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.finance_entries'::regclass
      and conname='finance_entries_payment_history_array_check'
  ) then
    alter table public.finance_entries
      add constraint finance_entries_payment_history_array_check
      check (jsonb_typeof(payment_history)='array');
  end if;
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.finance_entries'::regclass
      and conname='finance_entries_accounting_class_check'
  ) then
    alter table public.finance_entries
      add constraint finance_entries_accounting_class_check
      check (accounting_class in ('Operating','Capital Purchase','Loan Principal','Owner Withdrawal'));
  end if;
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.finance_entries'::regclass
      and conname='finance_entries_amount_paid_check'
  ) then
    alter table public.finance_entries
      add constraint finance_entries_amount_paid_check
      check (amount_paid>=0 and amount_paid<=amount);
  end if;
end $$;

update public.finance_entries
set payment_method=case lower(trim(payment_method))
  when 'cash' then 'Cash'
  when 'upi' then 'UPI'
  when 'bank transfer' then 'Bank Transfer'
  when 'cheque' then 'Cheque'
  when 'other' then 'Other'
  else 'Other'
end
where payment_method is not null
  and lower(trim(payment_method))<>'credit';

update public.finance_entries
set payment_method=null
where lower(trim(coalesce(payment_method,'')))='credit';

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.finance_entries'::regclass
      and conname='finance_entries_payment_method_check'
  ) then
    alter table public.finance_entries
      add constraint finance_entries_payment_method_check
      check (payment_method is null or payment_method in ('Cash','UPI','Bank Transfer','Cheque','Other'));
  end if;
end $$;

update public.finance_entries
set payment_history=jsonb_build_array(jsonb_build_object(
  'date',entry_date,
  'amount',amount,
  'payment_method',payment_method,
  'reference_number',null
))
where payment_history='[]'::jsonb
  and payment_method is not null
  and amount>0;

create or replace function public.validate_finance_entry_payments()
returns trigger
language plpgsql
set search_path=public,pg_temp
as $$
declare
  payment jsonb;
  paid_total numeric(12,2):=0;
  payment_amount numeric(12,2);
  payment_date date;
  payment_method text;
begin
  if jsonb_typeof(new.payment_history) is distinct from 'array' then
    raise exception 'Payment history must be a JSON array.';
  end if;

  for payment in select value from jsonb_array_elements(new.payment_history)
  loop
    payment_amount:=nullif(payment->>'amount','')::numeric;
    payment_date:=nullif(payment->>'date','')::date;
    payment_method:=payment->>'payment_method';
    if payment_amount is null or payment_amount<=0 then
      raise exception 'Each payment amount must be greater than zero.';
    end if;
    if payment_date is null then
      raise exception 'Each payment must have a payment date.';
    end if;
    if payment_method is null or payment_method not in ('Cash','UPI','Bank Transfer','Cheque','Other') then
      raise exception 'Each payment must use a supported payment mode.';
    end if;
    paid_total:=paid_total+payment_amount;
  end loop;

  paid_total:=round(paid_total,2);
  if paid_total>new.amount then
    raise exception 'Payments cannot exceed the transaction amount.';
  end if;

  new.amount_paid:=paid_total;
  new.payment_status:=case
    when paid_total=0 then 'Pending'
    when paid_total=new.amount then 'Paid'
    else 'Partial'
  end;
  return new;
end;
$$;

drop trigger if exists finance_entries_validate_payments on public.finance_entries;
create trigger finance_entries_validate_payments
before insert or update on public.finance_entries
for each row execute function public.validate_finance_entry_payments();

update public.finance_entries
set payment_history=payment_history;

create or replace function public.update_farm_opening_cash_balance(
  p_farm_id uuid,
  p_opening_cash_balance numeric
)
returns void
language plpgsql
security definer
set search_path=public,pg_temp
as $$
begin
  if auth.uid() is null or not exists (
    select 1 from public.farm_members m
    where m.farm_id=p_farm_id
      and m.user_id=auth.uid()
      and m.role in ('owner','manager')
  ) then
    raise exception 'Only farm owners and managers can change the opening cash balance.';
  end if;
  if p_opening_cash_balance is null or p_opening_cash_balance<0 then
    raise exception 'Opening cash balance must be non-negative.';
  end if;
  update public.farms
  set opening_cash_balance=round(p_opening_cash_balance,2)
  where id=p_farm_id;
  if not found then
    raise exception 'Farm not found.';
  end if;
end;
$$;

revoke all on function public.update_farm_opening_cash_balance(uuid,numeric) from public,anon;
grant execute on function public.update_farm_opening_cash_balance(uuid,numeric) to authenticated;

create index if not exists finance_entries_farm_type_date_idx
  on public.finance_entries(farm_id,entry_type,entry_date);
create index if not exists finance_entries_farm_due_date_idx
  on public.finance_entries(farm_id,due_date)
  where payment_status in ('Pending','Partial');

notify pgrst,'reload schema';
