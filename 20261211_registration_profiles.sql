-- Registration profiles and automatic first-farm provisioning.
-- Safe to run after schema.sql; all changes are repeatable.

alter table public.farms
  add column if not exists location text,
  add column if not exists farm_type text,
  add column if not exists number_of_goats integer not null default 0,
  add column if not exists number_of_sheep integer,
  add column if not exists ownership text;

do $$
begin
  if not exists (select 1 from pg_constraint where conrelid='public.farms'::regclass and conname='farms_registration_type_check') then
    alter table public.farms add constraint farms_registration_type_check
      check (farm_type is null or farm_type in ('Goat Farm','Sheep Farm','Both'));
  end if;
  if not exists (select 1 from pg_constraint where conrelid='public.farms'::regclass and conname='farms_registration_goats_check') then
    alter table public.farms add constraint farms_registration_goats_check
      check (number_of_goats >= 0);
  end if;
  if not exists (select 1 from pg_constraint where conrelid='public.farms'::regclass and conname='farms_registration_sheep_check') then
    alter table public.farms add constraint farms_registration_sheep_check
      check (number_of_sheep is null or number_of_sheep >= 0);
  end if;
  if not exists (select 1 from pg_constraint where conrelid='public.farms'::regclass and conname='farms_registration_ownership_check') then
    alter table public.farms add constraint farms_registration_ownership_check
      check (ownership is null or ownership in ('Owner','Partner','Employee'));
  end if;
end $$;

create table if not exists public.user_profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null,
  mobile_number text not null check (mobile_number ~ '^\+?[0-9]{8,15}$'),
  whatsapp_number text check (whatsapp_number is null or whatsapp_number ~ '^\+?[0-9]{8,15}$'),
  date_of_birth date,
  gender text not null check (gender in ('Female','Male','Other','Prefer not to say')),
  country text not null,
  state text not null,
  district text not null,
  city_village text not null,
  full_address text not null,
  pin_code text not null,
  profile_photo_path text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.user_profiles enable row level security;
drop policy if exists "users can view own profile" on public.user_profiles;
create policy "users can view own profile" on public.user_profiles
  for select to authenticated using (user_id = auth.uid());
drop policy if exists "users can update own profile" on public.user_profiles;
create policy "users can update own profile" on public.user_profiles
  for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
revoke all on public.user_profiles from public, anon;
grant select, update on public.user_profiles to authenticated;

create or replace function public.provision_registered_user()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  registration jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  mobile text := regexp_replace(coalesce(new.raw_user_meta_data->>'mobile_number', ''), '[^0-9+]', '', 'g');
  whatsapp text := nullif(regexp_replace(coalesce(new.raw_user_meta_data->>'whatsapp_number', ''), '[^0-9+]', '', 'g'), '');
  farm_uuid uuid;
  goat_count integer := case
    when coalesce(new.raw_user_meta_data->>'number_of_goats', '') ~ '^\d{1,8}$'
      then (new.raw_user_meta_data->>'number_of_goats')::integer
    else 0
  end;
  sheep_count integer := case
    when coalesce(new.raw_user_meta_data->>'number_of_sheep', '') ~ '^\d{1,8}$'
      then (new.raw_user_meta_data->>'number_of_sheep')::integer
    else null
  end;
begin
  if registration->>'registration_version' is distinct from '1' then
    return new;
  end if;

  insert into public.user_profiles (
    user_id, full_name, mobile_number, whatsapp_number, date_of_birth, gender,
    country, state, district, city_village, full_address, pin_code
  ) values (
    new.id,
    left(coalesce(nullif(trim(registration->>'full_name'), ''), 'New user'), 120),
    mobile,
    whatsapp,
    nullif(registration->>'date_of_birth', '')::date,
    case when registration->>'gender' in ('Female','Male','Other','Prefer not to say')
      then registration->>'gender' else 'Prefer not to say' end,
    left(coalesce(nullif(trim(registration->>'country'), ''), 'Not provided'), 100),
    left(coalesce(nullif(trim(registration->>'state'), ''), 'Not provided'), 100),
    left(coalesce(nullif(trim(registration->>'district'), ''), 'Not provided'), 100),
    left(coalesce(nullif(trim(registration->>'city_village'), ''), 'Not provided'), 100),
    left(coalesce(nullif(trim(registration->>'full_address'), ''), 'Not provided'), 500),
    left(coalesce(nullif(trim(registration->>'pin_code'), ''), 'Not provided'), 12)
  );

  insert into public.farms (name, created_by, location, farm_type, number_of_goats, number_of_sheep, ownership)
  values (
    left(coalesce(nullif(trim(registration->>'farm_name'), ''), 'My Farm'), 150),
    new.id,
    left(coalesce(nullif(trim(registration->>'farm_location'), ''), 'Not provided'), 250),
    case when registration->>'farm_type' in ('Goat Farm','Sheep Farm','Both')
      then registration->>'farm_type' else 'Goat Farm' end,
    goat_count,
    sheep_count,
    case when registration->>'farm_ownership' in ('Owner','Partner','Employee')
      then registration->>'farm_ownership' else 'Owner' end
  ) returning id into farm_uuid;

  insert into public.farm_members (farm_id, user_id, role)
  values (farm_uuid, new.id, 'owner');

  update auth.users set raw_user_meta_data = '{}'::jsonb where id = new.id;

  return new;
end;
$$;

revoke all on function public.provision_registered_user() from public, anon, authenticated;
drop trigger if exists provision_registered_user on auth.users;
create trigger provision_registered_user
  after insert on auth.users
  for each row execute function public.provision_registered_user();

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('profile-photos', 'profile-photos', false, 5242880, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set
  public = excluded.public,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "users can read own profile photos" on storage.objects;
create policy "users can read own profile photos" on storage.objects
  for select to authenticated using (
    bucket_id = 'profile-photos' and (storage.foldername(name))[1] = auth.uid()::text
  );
drop policy if exists "users can upload own profile photos" on storage.objects;
create policy "users can upload own profile photos" on storage.objects
  for insert to authenticated with check (
    bucket_id = 'profile-photos' and (storage.foldername(name))[1] = auth.uid()::text
  );
drop policy if exists "users can update own profile photos" on storage.objects;
create policy "users can update own profile photos" on storage.objects
  for update to authenticated using (
    bucket_id = 'profile-photos' and (storage.foldername(name))[1] = auth.uid()::text
  ) with check (
    bucket_id = 'profile-photos' and (storage.foldername(name))[1] = auth.uid()::text
  );
drop policy if exists "users can delete own profile photos" on storage.objects;
create policy "users can delete own profile photos" on storage.objects
  for delete to authenticated using (
    bucket_id = 'profile-photos' and (storage.foldername(name))[1] = auth.uid()::text
  );

notify pgrst, 'reload schema';
