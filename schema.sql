-- Goat Farm Manager: Supabase PostgreSQL setup
-- Run this whole script in Supabase Dashboard > SQL Editor > New query.
-- Uses authenticated user membership and row-level security (RLS).
create extension if not exists pgcrypto;

create table if not exists public.farms (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  created_by uuid not null references auth.users(id) on delete restrict,
  created_at timestamptz not null default now()
);
create table if not exists public.farm_members (
  farm_id uuid not null references public.farms(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null default 'owner' check (role in ('owner','manager','staff','viewer')),
  created_at timestamptz not null default now(),
  primary key (farm_id,user_id)
);
create or replace function public.is_farm_member(check_farm uuid)
returns boolean language sql stable security definer set search_path=public
as $$ select exists(select 1 from public.farm_members m where m.farm_id=check_farm and m.user_id=auth.uid()); $$;

create table if not exists public.goats (
 id uuid primary key default gen_random_uuid(),
 farm_id uuid not null references public.farms(id) on delete cascade,
 goat_id text not null,
 ear_tag text,
 name text,
 sex text check (sex in ('Male','Female','Unknown')),
 breed text,
 date_of_birth date,
 weight_kg numeric(8,2) check (weight_kg is null or weight_kg>=0),
 source text,
 status text not null default 'Active' check (status in ('Active','Sold','Dead','Transferred')),
 purchase_date date,
 purchase_amount numeric(12,2) check (purchase_amount is null or purchase_amount>=0),
 purchase_party text,
 sale_date date,
 sale_amount numeric(12,2) check (sale_amount is null or sale_amount>=0),
 sale_party text,
 pen text,
 maternal_vaccination_status text not null default 'Unknown'
  check (maternal_vaccination_status in ('Vaccinated','Not vaccinated','Unknown')),
 mother_goat_id text,
 father_goat_id text,
 notes text,
 created_by uuid not null default auth.uid() references auth.users(id),
 created_at timestamptz not null default now(),
 updated_at timestamptz not null default now(),
 unique(farm_id,goat_id)
);
alter table public.goats add column if not exists purchase_date date;
alter table public.goats add column if not exists purchase_amount numeric(12,2);
alter table public.goats add column if not exists purchase_party text;
alter table public.goats add column if not exists sale_date date;
alter table public.goats add column if not exists sale_amount numeric(12,2);
alter table public.goats add column if not exists sale_party text;
create table if not exists public.health_records (
 id uuid primary key default gen_random_uuid(), farm_id uuid not null references public.farms(id) on delete cascade,
 goat_id text not null, record_type text not null, record_date date not null, item_name text not null,
 dose text, batch_number text, expiry_date date, next_due_date date, administered_by text, cost numeric(12,2), outcome_notes text,
 created_by uuid not null default auth.uid() references auth.users(id), created_at timestamptz not null default now()
);
create table if not exists public.breeding_records (
 id uuid primary key default gen_random_uuid(), farm_id uuid not null references public.farms(id) on delete cascade,
 female_goat_id text not null, male_goat_id text, mating_date date not null, method text,
 pregnancy_check_date date, pregnancy_result text, expected_kidding_date date, notes text,
 created_by uuid not null default auth.uid() references auth.users(id), created_at timestamptz not null default now()
);
create table if not exists public.birth_records (
 id uuid primary key default gen_random_uuid(), farm_id uuid not null references public.farms(id) on delete cascade,
 mother_goat_id text not null, father_goat_id text, birth_date date not null, male_kids integer not null default 0 check (male_kids>=0),
 female_kids integer not null default 0 check (female_kids>=0), stillborn_kids integer not null default 0 check (stillborn_kids>=0),
 birth_type text, notes text, created_by uuid not null default auth.uid() references auth.users(id), created_at timestamptz not null default now()
);
create table if not exists public.mortality_records (
 id uuid primary key default gen_random_uuid(), farm_id uuid not null references public.farms(id) on delete cascade,
 goat_id text not null, death_date date not null, cause text, vet_findings text, estimated_loss numeric(12,2), disposal_details text,
 created_by uuid not null default auth.uid() references auth.users(id), created_at timestamptz not null default now()
);
alter table public.goats add column if not exists death_date date;
alter table public.mortality_records add column if not exists death_time time;
alter table public.mortality_records add column if not exists symptoms_before_death text;
alter table public.mortality_records add column if not exists treatment_medicines text;
alter table public.mortality_records add column if not exists veterinary_doctor_details text;
alter table public.mortality_records add column if not exists sold_amount numeric(12,2);
alter table public.mortality_records add column if not exists disposal_date date;
alter table public.mortality_records add column if not exists reported_by text;
alter table public.mortality_records add column if not exists remarks text;
alter table public.mortality_records add column if not exists previous_goat_status text;
alter table public.mortality_records add column if not exists previous_goat_death_date date;
update public.mortality_records
set estimated_loss=greatest(coalesce(estimated_loss,0),0);
update public.mortality_records
set sold_amount=0
where sold_amount is null or sold_amount<0;
update public.mortality_records
set sold_amount=estimated_loss
where sold_amount>estimated_loss;
alter table public.mortality_records alter column estimated_loss set default 0;
alter table public.mortality_records alter column estimated_loss set not null;
alter table public.mortality_records alter column sold_amount set default 0;
alter table public.mortality_records alter column sold_amount set not null;
alter table public.mortality_records drop constraint if exists mortality_records_estimated_loss_nonnegative;
alter table public.mortality_records add constraint mortality_records_estimated_loss_nonnegative check (estimated_loss>=0);
alter table public.mortality_records drop constraint if exists mortality_records_sold_amount_nonnegative;
alter table public.mortality_records add constraint mortality_records_sold_amount_nonnegative check (sold_amount>=0);
alter table public.mortality_records drop constraint if exists mortality_records_sold_amount_within_estimate;
alter table public.mortality_records add constraint mortality_records_sold_amount_within_estimate check (sold_amount<=estimated_loss);
create unique index if not exists mortality_records_farm_goat_uidx on public.mortality_records(farm_id,goat_id);

create or replace function public.capture_mortality_goat_state()
returns trigger language plpgsql set search_path=public
as $$
declare goat_status text; goat_death_date date;
begin
 select g.status,g.death_date into goat_status,goat_death_date
 from public.goats g
 where g.farm_id=new.farm_id and g.goat_id=new.goat_id;
 if not found then
  raise exception 'Goat % was not found in this farm.',new.goat_id;
 end if;
 if tg_op='UPDATE' and new.farm_id=old.farm_id and new.goat_id=old.goat_id then
  new.previous_goat_status:=old.previous_goat_status;
  new.previous_goat_death_date:=old.previous_goat_death_date;
 else
  new.previous_goat_status:=goat_status;
  new.previous_goat_death_date:=goat_death_date;
 end if;
 return new;
end $$;

create or replace function public.sync_mortality_goat_status()
returns trigger language plpgsql set search_path=public
as $$
begin
 if tg_op='DELETE' then
  if old.previous_goat_status is not null then
   update public.goats g
   set status=old.previous_goat_status,death_date=old.previous_goat_death_date
   where g.farm_id=old.farm_id and g.goat_id=old.goat_id
     and g.status='Dead' and g.death_date=old.death_date
     and not exists(select 1 from public.mortality_records m where m.farm_id=old.farm_id and m.goat_id=old.goat_id);
  end if;
  return old;
 end if;
 if tg_op='UPDATE' and (new.farm_id is distinct from old.farm_id or new.goat_id is distinct from old.goat_id) then
  if old.previous_goat_status is not null then
   update public.goats g
   set status=old.previous_goat_status,death_date=old.previous_goat_death_date
   where g.farm_id=old.farm_id and g.goat_id=old.goat_id
     and g.status='Dead' and g.death_date=old.death_date
     and not exists(select 1 from public.mortality_records m where m.farm_id=old.farm_id and m.goat_id=old.goat_id);
  end if;
 end if;
 update public.goats g
 set status='Dead',death_date=new.death_date
 where g.farm_id=new.farm_id and g.goat_id=new.goat_id;
 return new;
end $$;

drop trigger if exists mortality_capture_goat_state on public.mortality_records;
create trigger mortality_capture_goat_state
before insert or update on public.mortality_records
for each row execute function public.capture_mortality_goat_state();
drop trigger if exists mortality_sync_goat_status on public.mortality_records;
create trigger mortality_sync_goat_status
after insert or update or delete on public.mortality_records
for each row execute function public.sync_mortality_goat_status();

update public.goats g
set status='Dead',death_date=m.death_date
from public.mortality_records m
where m.farm_id=g.farm_id and m.goat_id=g.goat_id;
create table if not exists public.transactions (
 id uuid primary key default gen_random_uuid(), farm_id uuid not null references public.farms(id) on delete cascade,
 transaction_type text not null check (transaction_type in ('Purchase','Sale')), transaction_date date not null,
 party_name text, phone text, goat_ids text, quantity integer, total_amount numeric(12,2) not null default 0,
 amount_paid numeric(12,2) not null default 0, invoice_number text, notes text,
 created_by uuid not null default auth.uid() references auth.users(id), created_at timestamptz not null default now()
);
create table if not exists public.inventory (
 id uuid primary key default gen_random_uuid(), farm_id uuid not null references public.farms(id) on delete cascade,
 item_name text not null, category text, unit text, quantity_added numeric(12,3) default 0,
 quantity_used numeric(12,3) default 0, supplier text, expiry_date date, unit_cost numeric(12,2),
 total_cost numeric(12,2), delivery_charges numeric(12,2) not null default 0, notes text,
 created_by uuid not null default auth.uid() references auth.users(id), created_at timestamptz not null default now()
);
alter table public.inventory drop column if exists reorder_level;
alter table public.inventory drop column if exists opening_stock;
alter table public.inventory add column if not exists total_cost numeric(12,2);
alter table public.inventory add column if not exists delivery_charges numeric(12,2) not null default 0;
update public.inventory
set quantity_added=0
where category='Feed' and (quantity_added is null or quantity_added<0);
update public.inventory
set quantity_used=0
where category='Feed' and (quantity_used is null or quantity_used<0);
update public.inventory
set unit_cost=0
where category='Feed' and (unit_cost is null or unit_cost<0);
update public.inventory
set delivery_charges=0
where category='Feed' and (delivery_charges is null or delivery_charges<0);
update public.inventory
set quantity_used=quantity_added
where category='Feed' and quantity_used>quantity_added;
alter table public.inventory drop constraint if exists inventory_feed_purchased_nonnegative;
alter table public.inventory add constraint inventory_feed_purchased_nonnegative check (category is distinct from 'Feed' or coalesce(quantity_added,0)>=0);
alter table public.inventory drop constraint if exists inventory_feed_consumed_nonnegative;
alter table public.inventory add constraint inventory_feed_consumed_nonnegative check (category is distinct from 'Feed' or coalesce(quantity_used,0)>=0);
alter table public.inventory drop constraint if exists inventory_feed_cost_nonnegative;
alter table public.inventory add constraint inventory_feed_cost_nonnegative check (category is distinct from 'Feed' or coalesce(unit_cost,0)>=0);
alter table public.inventory drop constraint if exists inventory_feed_transport_nonnegative;
alter table public.inventory add constraint inventory_feed_transport_nonnegative check (category is distinct from 'Feed' or coalesce(delivery_charges,0)>=0);
alter table public.inventory drop constraint if exists inventory_feed_consumed_limit;
alter table public.inventory add constraint inventory_feed_consumed_limit check (category is distinct from 'Feed' or coalesce(quantity_used,0)<=coalesce(quantity_added,0));
update public.inventory
set total_cost = round(coalesce(quantity_added, 0) * coalesce(unit_cost, 0) + coalesce(delivery_charges, 0), 2)
where (quantity_added is not null and unit_cost is not null) or delivery_charges > 0;
create table if not exists public.finance_entries (
 id uuid primary key default gen_random_uuid(), farm_id uuid not null references public.farms(id) on delete cascade,
 entry_type text not null check (entry_type in ('Income','Expense')), entry_date date not null, category text not null,
 amount numeric(12,2) not null check (amount>=0), payment_method text, description text,
 created_by uuid not null default auth.uid() references auth.users(id), created_at timestamptz not null default now()
);

-- Farm creation: after signing up, replace YOUR_AUTH_USER_UUID and run this snippet once.
-- insert into public.farms(name,created_by) values ('My Goat Farm','YOUR_AUTH_USER_UUID') returning id;
-- insert into public.farm_members(farm_id,user_id,role) values ('RETURNED_FARM_UUID','YOUR_AUTH_USER_UUID','owner');

alter table public.farms enable row level security;
alter table public.farm_members enable row level security;
alter table public.goats enable row level security;
alter table public.health_records enable row level security;
alter table public.breeding_records enable row level security;
alter table public.birth_records enable row level security;
alter table public.mortality_records enable row level security;
alter table public.transactions enable row level security;
alter table public.inventory enable row level security;
alter table public.finance_entries enable row level security;

drop policy if exists "members can view farms" on public.farms;
create policy "members can view farms" on public.farms for select to authenticated using (public.is_farm_member(id) or created_by=auth.uid());
drop policy if exists "owners can create farms" on public.farms;
create policy "owners can create farms" on public.farms for insert to authenticated with check (created_by=auth.uid());

drop policy if exists "members can view membership" on public.farm_members;
create policy "members can view membership" on public.farm_members for select to authenticated using (user_id=auth.uid() or public.is_farm_member(farm_id));
drop policy if exists "farm creator can add first membership" on public.farm_members;
create policy "farm creator can add first membership" on public.farm_members for insert to authenticated with check (user_id=auth.uid() and exists(select 1 from public.farms f where f.id=farm_id and f.created_by=auth.uid()));

do $$
declare tbl text;
begin
 foreach tbl in array array['goats','health_records','breeding_records','birth_records','mortality_records','transactions','inventory','finance_entries'] loop
   execute format('drop policy if exists "farm members read %1$s" on public.%1$I',tbl);
   execute format('create policy "farm members read %1$s" on public.%1$I for select to authenticated using (public.is_farm_member(farm_id))',tbl);
   execute format('drop policy if exists "farm members insert %1$s" on public.%1$I',tbl);
   execute format('create policy "farm members insert %1$s" on public.%1$I for insert to authenticated with check (public.is_farm_member(farm_id) and created_by=auth.uid())',tbl);
   execute format('drop policy if exists "farm members update %1$s" on public.%1$I',tbl);
   execute format('create policy "farm members update %1$s" on public.%1$I for update to authenticated using (public.is_farm_member(farm_id)) with check (public.is_farm_member(farm_id))',tbl);
   execute format('drop policy if exists "farm members delete %1$s" on public.%1$I',tbl);
   execute format('create policy "farm members delete %1$s" on public.%1$I for delete to authenticated using (public.is_farm_member(farm_id))',tbl);
 end loop;
end $$;

create index if not exists goats_farm_goat_id_idx on public.goats(farm_id,goat_id);
create index if not exists health_farm_due_idx on public.health_records(farm_id,next_due_date);
create index if not exists breeding_farm_expected_idx on public.breeding_records(farm_id,expected_kidding_date);
create index if not exists finance_farm_date_idx on public.finance_entries(farm_id,entry_date);

notify pgrst, 'reload schema';
