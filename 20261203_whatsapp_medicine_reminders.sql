-- WhatsApp medicine reminder configuration and delivery deduplication.
-- Run after schema.sql and 20261020_vaccination_module.sql.

create table if not exists public.medicine_whatsapp_settings (
  farm_id uuid primary key references public.farms(id) on delete cascade,
  recipient_phone text check (recipient_phone is null or recipient_phone ~ '^\+[1-9][0-9]{7,14}$'),
  enabled boolean not null default false,
  consent_confirmed boolean not null default false,
  updated_by uuid not null default auth.uid() references auth.users(id),
  updated_at timestamptz not null default now(),
  check (not enabled or (recipient_phone is not null and consent_confirmed))
);

alter table public.medicine_whatsapp_settings enable row level security;

drop policy if exists "farm members read WhatsApp reminder settings" on public.medicine_whatsapp_settings;
drop policy if exists "farm managers read WhatsApp reminder settings" on public.medicine_whatsapp_settings;
create policy "farm managers read WhatsApp reminder settings"
  on public.medicine_whatsapp_settings for select to authenticated
  using (
    exists (
      select 1 from public.farm_members m
      where m.farm_id = medicine_whatsapp_settings.farm_id
        and m.user_id = auth.uid()
        and m.role in ('owner', 'manager')
    )
  );

drop policy if exists "farm managers create WhatsApp reminder settings" on public.medicine_whatsapp_settings;
create policy "farm managers create WhatsApp reminder settings"
  on public.medicine_whatsapp_settings for insert to authenticated
  with check (
    updated_by = auth.uid()
    and exists (
      select 1 from public.farm_members m
      where m.farm_id = medicine_whatsapp_settings.farm_id
        and m.user_id = auth.uid()
        and m.role in ('owner', 'manager')
    )
  );

drop policy if exists "farm managers update WhatsApp reminder settings" on public.medicine_whatsapp_settings;
create policy "farm managers update WhatsApp reminder settings"
  on public.medicine_whatsapp_settings for update to authenticated
  using (
    exists (
      select 1 from public.farm_members m
      where m.farm_id = medicine_whatsapp_settings.farm_id
        and m.user_id = auth.uid()
        and m.role in ('owner', 'manager')
    )
  )
  with check (
    updated_by = auth.uid()
    and exists (
      select 1 from public.farm_members m
      where m.farm_id = medicine_whatsapp_settings.farm_id
        and m.user_id = auth.uid()
        and m.role in ('owner', 'manager')
    )
  );

revoke all on public.medicine_whatsapp_settings from anon;
grant select, insert, update on public.medicine_whatsapp_settings to authenticated;

create table if not exists public.medicine_reminder_deliveries (
  id bigint generated always as identity primary key,
  farm_id uuid not null references public.farms(id) on delete cascade,
  health_record_id uuid not null references public.health_records(id) on delete cascade,
  due_date date not null,
  reminder_offset_days smallint not null check (reminder_offset_days in (0, 3)),
  status text not null check (status in ('sending', 'sent', 'failed')),
  claimed_at timestamptz not null default now(),
  sent_at timestamptz,
  provider_message_id text,
  last_error text,
  unique (health_record_id, due_date, reminder_offset_days)
);

alter table public.medicine_reminder_deliveries enable row level security;
revoke all on public.medicine_reminder_deliveries from anon, authenticated;
grant select, insert, update, delete on public.medicine_reminder_deliveries to service_role;
grant usage, select on sequence public.medicine_reminder_deliveries_id_seq to service_role;

create or replace function public.claim_medicine_reminder(
  p_farm_id uuid,
  p_health_record_id uuid,
  p_due_date date,
  p_reminder_offset_days smallint
)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_claimed boolean;
begin
  insert into public.medicine_reminder_deliveries (
    farm_id, health_record_id, due_date, reminder_offset_days, status, claimed_at, last_error
  )
  values (p_farm_id, p_health_record_id, p_due_date, p_reminder_offset_days, 'sending', now(), null)
  on conflict (health_record_id, due_date, reminder_offset_days) do update
    set status = 'sending', claimed_at = now(), last_error = null, sent_at = null, provider_message_id = null
    where public.medicine_reminder_deliveries.status = 'failed'
       or (
         public.medicine_reminder_deliveries.status = 'sending'
         and public.medicine_reminder_deliveries.claimed_at < now() - interval '30 minutes'
       )
  returning true into v_claimed;

  return coalesce(v_claimed, false);
end;
$$;

revoke all on function public.claim_medicine_reminder(uuid, uuid, date, smallint) from public, anon, authenticated;
grant execute on function public.claim_medicine_reminder(uuid, uuid, date, smallint) to service_role;

notify pgrst, 'reload schema';
