-- Birth & Kids module: individual kid history, goat registration, and maternal recovery.
-- Run after schema.sql. Safe to rerun.

alter table public.farms
  add column if not exists post_kidding_recovery_days integer not null default 60;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.farms'::regclass
      and conname='farms_post_kidding_recovery_days_check'
  ) then
    alter table public.farms
      add constraint farms_post_kidding_recovery_days_check
      check (post_kidding_recovery_days between 0 and 365);
  end if;
end $$;

alter table public.birth_records
  add column if not exists birth_time time,
  add column if not exists pregnancy_type text,
  add column if not exists mother_health_status text,
  add column if not exists delivery_complications boolean not null default false,
  add column if not exists kid_details jsonb not null default '[]'::jsonb,
  add column if not exists recovery_days integer,
  add column if not exists previous_mother_breeding_status text,
  add column if not exists previous_mother_available_date date,
  add column if not exists assigned_mother_breeding_status text,
  add column if not exists assigned_mother_available_date date;

alter table public.goats
  add column if not exists birth_record_id uuid references public.birth_records(id) on delete set null,
  add column if not exists birth_health_status text,
  add column if not exists colostrum_given text,
  add column if not exists breeding_status text,
  add column if not exists available_for_breeding_date date;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.birth_records'::regclass
      and conname='birth_records_kid_details_array_check'
  ) then
    alter table public.birth_records
      add constraint birth_records_kid_details_array_check
      check (jsonb_typeof(kid_details)='array');
  end if;
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.birth_records'::regclass
      and conname='birth_records_mother_health_status_check'
  ) then
    alter table public.birth_records
      add constraint birth_records_mother_health_status_check
      check (mother_health_status is null or mother_health_status in ('Healthy','Weak','Needs Treatment'));
  end if;
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.goats'::regclass
      and conname='goats_birth_health_status_check'
  ) then
    alter table public.goats
      add constraint goats_birth_health_status_check
      check (birth_health_status is null or birth_health_status in ('Healthy','Weak','Sick','Stillborn'));
  end if;
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.goats'::regclass
      and conname='goats_colostrum_given_check'
  ) then
    alter table public.goats
      add constraint goats_colostrum_given_check
      check (colostrum_given is null or colostrum_given in ('Yes','No'));
  end if;
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.goats'::regclass
      and conname='goats_breeding_status_check'
  ) then
    alter table public.goats
      add constraint goats_breeding_status_check
      check (breeding_status is null or breeding_status in ('Recovering','Available for Breeding'));
  end if;
end $$;

drop policy if exists "owners and managers update farm settings" on public.farms;
create policy "owners and managers update farm settings" on public.farms
  for update to authenticated
  using (exists (
    select 1 from public.farm_members m
    where m.farm_id=id and m.user_id=auth.uid() and m.role in ('owner','manager')
  ))
  with check (exists (
    select 1 from public.farm_members m
    where m.farm_id=id and m.user_id=auth.uid() and m.role in ('owner','manager')
  ));

create index if not exists goats_farm_birth_record_idx
  on public.goats(farm_id,birth_record_id);

create or replace function public.refresh_maternal_recovery_status(p_farm_id uuid)
returns integer
language plpgsql
set search_path=public,pg_temp
as $$
declare updated_count integer;
begin
  if not public.is_farm_member(p_farm_id) then
    raise exception 'Farm membership is required.';
  end if;
  update public.goats
  set breeding_status='Available for Breeding'
  where farm_id=p_farm_id
    and breeding_status='Recovering'
    and available_for_breeding_date is not null
    and available_for_breeding_date<=current_date;
  get diagnostics updated_count=row_count;
  return updated_count;
end;
$$;

create or replace function public.save_birth_record(
  p_farm_id uuid,
  p_record_id uuid,
  p_birth jsonb
)
returns uuid
language plpgsql
set search_path=public,pg_temp
as $$
declare
  v_existing public.birth_records%rowtype;
  v_mother public.goats%rowtype;
  v_father public.goats%rowtype;
  v_kid jsonb;
  v_kids jsonb;
  v_saved_kids jsonb := '[]'::jsonb;
  v_record_id uuid;
  v_mother_id text;
  v_father_id text;
  v_birth_date date;
  v_male_count integer;
  v_female_count integer;
  v_kid_count integer;
  v_detail_male_count integer;
  v_detail_female_count integer;
  v_stillborn_count integer;
  v_recovery_days integer;
  v_available_date date;
  v_assigned_status text;
  v_previous_status text;
  v_previous_available_date date;
  v_kid_id text;
  v_saved_kid_id text;
  v_sex text;
  v_health_status text;
  v_colostrum text;
  v_weight numeric;
  v_notes text;
  v_used_goat_ids text[] := '{}';
begin
  if not public.is_farm_member(p_farm_id) then
    raise exception 'Farm membership is required.';
  end if;
  if jsonb_typeof(p_birth) is distinct from 'object' then
    raise exception 'Birth record data is invalid.';
  end if;

  v_mother_id := upper(trim(coalesce(p_birth->>'mother_goat_id','')));
  v_father_id := nullif(upper(trim(coalesce(p_birth->>'father_goat_id',''))),'');
  v_birth_date := nullif(p_birth->>'birth_date','')::date;
  v_male_count := coalesce(nullif(p_birth->>'male_kids','')::integer,0);
  v_female_count := coalesce(nullif(p_birth->>'female_kids','')::integer,0);
  v_kids := p_birth->'kid_details';
  if v_mother_id='' or v_birth_date is null then
    raise exception 'Select a mother and enter the birth date.';
  end if;
  if v_birth_date>current_date then
    raise exception 'Birth date cannot be in the future.';
  end if;
  if v_male_count<0 or v_female_count<0 or v_male_count+v_female_count=0
     or v_male_count+v_female_count>100 then
    raise exception 'Enter a positive whole-number kid count.';
  end if;
  if jsonb_typeof(v_kids) is distinct from 'array' then
    raise exception 'Individual kid details are required.';
  end if;

  select count(*),
         count(*) filter (where value->>'sex'='Male'),
         count(*) filter (where value->>'sex'='Female'),
         count(*) filter (where value->>'health_status'='Stillborn')
  into v_kid_count,v_detail_male_count,v_detail_female_count,v_stillborn_count
  from jsonb_array_elements(v_kids);
  if v_detail_male_count<>v_male_count or v_detail_female_count<>v_female_count
     or v_kid_count<>v_male_count+v_female_count then
    raise exception 'Kid counts must match the individual kid details.';
  end if;
  if (select count(distinct kid.value->>'goat_id')
      from jsonb_array_elements(v_kids) as kid(value))<>v_kid_count then
    raise exception 'Each kid must have a unique generated Goat ID.';
  end if;
  if exists (
    select 1 from jsonb_array_elements(v_kids) as kid(value)
    where coalesce(trim(kid.value->>'goat_id'),'')=''
       or kid.value->>'sex' not in ('Male','Female')
       or kid.value->>'health_status' not in ('Healthy','Weak','Sick','Stillborn')
       or kid.value->>'colostrum_given' not in ('Yes','No')
       or (kid.value->>'health_status'='Stillborn' and kid.value->>'colostrum_given'<>'No')
  ) then
    raise exception 'One or more individual kid details are invalid.';
  end if;

  select * into v_mother
  from public.goats
  where farm_id=p_farm_id and goat_id=v_mother_id and sex='Female'
  for update;
  if not found then
    raise exception 'The selected mother was not found as a registered female goat.';
  end if;
  if v_father_id is not null then
    select * into v_father
    from public.goats
    where farm_id=p_farm_id and goat_id=v_father_id and sex='Male';
    if not found then
      raise exception 'The selected father was not found as a registered male goat.';
    end if;
  end if;

  select post_kidding_recovery_days into v_recovery_days
  from public.farms where id=p_farm_id;
  if not found then
    raise exception 'Farm settings could not be found.';
  end if;
  v_available_date := v_birth_date+v_recovery_days;
  v_assigned_status := case
    when v_available_date<=current_date then 'Available for Breeding'
    else 'Recovering'
  end;

  if p_record_id is not null then
    select * into v_existing
    from public.birth_records
    where id=p_record_id and farm_id=p_farm_id
    for update;
    if not found then
      raise exception 'Birth record was not found or cannot be edited.';
    end if;
    if v_existing.mother_goat_id=v_mother_id then
      v_previous_status := v_existing.previous_mother_breeding_status;
      v_previous_available_date := v_existing.previous_mother_available_date;
    else
      update public.goats
      set breeding_status=v_existing.previous_mother_breeding_status,
          available_for_breeding_date=v_existing.previous_mother_available_date
      where farm_id=p_farm_id
        and goat_id=v_existing.mother_goat_id
        and breeding_status is not distinct from v_existing.assigned_mother_breeding_status
        and available_for_breeding_date is not distinct from v_existing.assigned_mother_available_date;
      v_previous_status := v_mother.breeding_status;
      v_previous_available_date := v_mother.available_for_breeding_date;
    end if;
    if v_mother_id<>v_existing.mother_goat_id
       and v_mother.breeding_status='Recovering'
       and v_mother.available_for_breeding_date>current_date then
      raise exception 'The selected mother is still in her recovery period.';
    end if;
    v_record_id := p_record_id;
    update public.birth_records
    set mother_goat_id=v_mother_id,
        father_goat_id=v_father_id,
        birth_date=v_birth_date,
        birth_time=nullif(p_birth->>'birth_time','')::time,
        male_kids=v_male_count,
        female_kids=v_female_count,
        stillborn_kids=v_stillborn_count,
        birth_type=nullif(p_birth->>'birth_type',''),
        pregnancy_type=nullif(p_birth->>'pregnancy_type',''),
        mother_health_status=nullif(p_birth->>'mother_health_status',''),
        delivery_complications=coalesce((p_birth->>'delivery_complications')::boolean,false),
        notes=nullif(trim(p_birth->>'notes'),''),
        recovery_days=v_recovery_days,
        previous_mother_breeding_status=v_previous_status,
        previous_mother_available_date=v_previous_available_date,
        assigned_mother_breeding_status=v_assigned_status,
        assigned_mother_available_date=v_available_date
    where id=v_record_id and farm_id=p_farm_id;
  else
    if v_mother.breeding_status='Recovering'
       and v_mother.available_for_breeding_date>current_date then
      raise exception 'The selected mother is still in her recovery period.';
    end if;
    v_previous_status := v_mother.breeding_status;
    v_previous_available_date := v_mother.available_for_breeding_date;
    insert into public.birth_records (
      farm_id,mother_goat_id,father_goat_id,birth_date,birth_time,male_kids,
      female_kids,stillborn_kids,birth_type,pregnancy_type,mother_health_status,
      delivery_complications,notes,recovery_days,previous_mother_breeding_status,
      previous_mother_available_date,assigned_mother_breeding_status,
      assigned_mother_available_date,created_by
    ) values (
      p_farm_id,v_mother_id,v_father_id,v_birth_date,
      nullif(p_birth->>'birth_time','')::time,v_male_count,v_female_count,
      v_stillborn_count,nullif(p_birth->>'birth_type',''),
      nullif(p_birth->>'pregnancy_type',''),
      nullif(p_birth->>'mother_health_status',''),
      coalesce((p_birth->>'delivery_complications')::boolean,false),
      nullif(trim(p_birth->>'notes'),''),v_recovery_days,v_previous_status,
      v_previous_available_date,v_assigned_status,v_available_date,auth.uid()
    ) returning id into v_record_id;
  end if;

  update public.goats
  set breeding_status=v_assigned_status,
      available_for_breeding_date=v_available_date
  where farm_id=p_farm_id and goat_id=v_mother_id;

  for v_kid in select value from jsonb_array_elements(v_kids)
  loop
    v_kid_id := upper(trim(v_kid->>'goat_id'));
    v_sex := v_kid->>'sex';
    v_health_status := v_kid->>'health_status';
    v_colostrum := v_kid->>'colostrum_given';
    v_weight := nullif(v_kid->>'birth_weight_kg','')::numeric;
    v_notes := nullif(trim(v_kid->>'remarks'),'');

    if exists (
      select 1 from public.birth_records b
      cross join lateral jsonb_array_elements(b.kid_details) as existing_kid(value)
      where b.farm_id=p_farm_id and b.id<>v_record_id
        and existing_kid.value->>'goat_id'=v_kid_id
    ) then
      raise exception 'Generated Goat ID % is already used by another birth record.',v_kid_id;
    end if;

    if v_health_status='Stillborn' then
      if exists (select 1 from public.goats where farm_id=p_farm_id and goat_id=v_kid_id) then
        raise exception 'A registered goat cannot be changed to stillborn.';
      end if;
      v_saved_kid_id := v_kid_id;
    else
      if exists (
        select 1 from public.goats
        where farm_id=p_farm_id and goat_id=v_kid_id
          and birth_record_id is not null and birth_record_id<>v_record_id
      ) then
        raise exception 'Generated Goat ID % is already registered.',v_kid_id;
      end if;

      select goat_id into v_saved_kid_id
      from public.goats
      where farm_id=p_farm_id and goat_id=v_kid_id
        and (birth_record_id=v_record_id or (
          birth_record_id is null
          and mother_goat_id=v_mother_id
          and father_goat_id is not distinct from v_father_id
          and date_of_birth=v_birth_date
          and sex=v_sex
        ))
      for update;

      if v_saved_kid_id is null then
        select goat_id into v_saved_kid_id
        from public.goats
        where farm_id=p_farm_id
          and birth_record_id is null
          and mother_goat_id=v_mother_id
          and father_goat_id is not distinct from v_father_id
          and date_of_birth=v_birth_date
          and sex=v_sex
          and not (goat_id=any(v_used_goat_ids))
        order by created_at,id
        limit 1
        for update;
      end if;

      if v_saved_kid_id is null then
        v_saved_kid_id := v_kid_id;
        insert into public.goats (
          farm_id,goat_id,sex,breed,date_of_birth,weight_kg,source,status,
          mother_goat_id,father_goat_id,notes,birth_record_id,
          birth_health_status,colostrum_given,created_by
        ) values (
          p_farm_id,v_saved_kid_id,v_sex,nullif(trim(v_kid->>'breed'),''),
          v_birth_date,v_weight,'Farm born','Active',v_mother_id,v_father_id,
          v_notes,v_record_id,v_health_status,v_colostrum,auth.uid()
        );
      else
        update public.goats
        set sex=v_sex,
            breed=nullif(trim(v_kid->>'breed'),''),
            date_of_birth=v_birth_date,
            weight_kg=v_weight,
            source='Farm born',
            mother_goat_id=v_mother_id,
            father_goat_id=v_father_id,
            notes=v_notes,
            birth_record_id=v_record_id,
            birth_health_status=v_health_status,
            colostrum_given=v_colostrum
        where farm_id=p_farm_id and goat_id=v_saved_kid_id;
      end if;
      v_used_goat_ids := array_append(v_used_goat_ids,v_saved_kid_id);
    end if;

    v_saved_kids := v_saved_kids || jsonb_set(v_kid,'{goat_id}',to_jsonb(v_saved_kid_id),true);
  end loop;

  update public.goats
  set birth_record_id=null
  where farm_id=p_farm_id and birth_record_id=v_record_id
    and not (goat_id=any(v_used_goat_ids));

  update public.birth_records
  set kid_details=v_saved_kids
  where id=v_record_id and farm_id=p_farm_id;
  return v_record_id;
end;
$$;

create or replace function public.delete_birth_record(p_farm_id uuid,p_record_id uuid)
returns boolean
language plpgsql
set search_path=public,pg_temp
as $$
declare v_birth public.birth_records%rowtype;
begin
  if not public.is_farm_member(p_farm_id) then
    raise exception 'Farm membership is required.';
  end if;
  select * into v_birth
  from public.birth_records
  where id=p_record_id and farm_id=p_farm_id
  for update;
  if not found then
    return false;
  end if;

  update public.goats
  set birth_record_id=null
  where farm_id=p_farm_id and birth_record_id=p_record_id;
  update public.goats
  set breeding_status=v_birth.previous_mother_breeding_status,
      available_for_breeding_date=v_birth.previous_mother_available_date
  where farm_id=p_farm_id and goat_id=v_birth.mother_goat_id
    and breeding_status is not distinct from v_birth.assigned_mother_breeding_status
    and available_for_breeding_date is not distinct from v_birth.assigned_mother_available_date;
  delete from public.birth_records where id=p_record_id and farm_id=p_farm_id;
  return true;
end;
$$;

create or replace function public.guard_breeding_during_recovery()
returns trigger
language plpgsql
set search_path=public,pg_temp
as $$
declare v_status text; v_available_date date;
begin
  select breeding_status,available_for_breeding_date
  into v_status,v_available_date
  from public.goats
  where farm_id=new.farm_id and goat_id=new.female_goat_id and sex='Female'
  for update;
  if not found then
    raise exception 'The selected female goat is not registered in this farm.';
  end if;
  if v_status='Recovering' and v_available_date>current_date then
    raise exception 'The selected goat is still in her post-kidding recovery period.';
  end if;
  if v_status='Recovering' then
    update public.goats
    set breeding_status='Available for Breeding'
    where farm_id=new.farm_id and goat_id=new.female_goat_id;
  end if;
  return new;
end;
$$;

drop trigger if exists breeding_recovery_guard_insert on public.breeding_records;
create trigger breeding_recovery_guard_insert
before insert on public.breeding_records
for each row execute function public.guard_breeding_during_recovery();
drop trigger if exists breeding_recovery_guard_update on public.breeding_records;
create trigger breeding_recovery_guard_update
before update of farm_id,female_goat_id on public.breeding_records
for each row execute function public.guard_breeding_during_recovery();

revoke all on function public.refresh_maternal_recovery_status(uuid) from public,anon;
revoke all on function public.save_birth_record(uuid,uuid,jsonb) from public,anon;
revoke all on function public.delete_birth_record(uuid,uuid) from public,anon;
grant execute on function public.refresh_maternal_recovery_status(uuid) to authenticated;
grant execute on function public.save_birth_record(uuid,uuid,jsonb) to authenticated;
grant execute on function public.delete_birth_record(uuid,uuid) to authenticated;

notify pgrst,'reload schema';
