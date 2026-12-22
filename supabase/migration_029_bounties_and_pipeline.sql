-- Migration 029: bounties on the recruiting list (now the profession vote's
-- top five) and the admin-only recruiting pipeline. Safe to run again.

-- ---------- Recruiting list ----------
alter table open_categories add column if not exists bounty numeric(10,2);
alter table open_categories add column if not exists keywords text;

delete from open_categories
  where lower(name) in ('hair salon / barber shop', 'landscaper/lawn care', 'plumber') and bounty is null;

insert into open_categories (name, bounty, keywords, sort_order)
select v.name, v.bounty, v.keywords, v.sort_order
from (values
  ('Hairdresser', 300, 'hair salon, beauty salon, barber shop, barber, hair stylist', 1),
  ('Massage Therapist', 300, 'massage', 2),
  ('Primary Care Doctor', 300, 'primary care, family practice, family doctor, physician', 3),
  ('CPA', 250, 'certified public accountant, accountant, accounting, tax preparation', 4),
  ('Estate Planning Attorney', 250, 'estate planning', 5)
) as v(name, bounty, keywords, sort_order)
where not exists (select 1 from open_categories o where lower(o.name) = lower(v.name));

-- ---------- Pipeline ----------
create table if not exists pipeline (
  contact_id uuid primary key references contacts(id) on delete cascade,
  stage text not null default 'new'
    check (stage in ('new', 'contacted', 'invited', 'visited', 'applied', 'joined', 'not_now')),
  note text,
  created_at timestamptz not null default now(),
  stage_changed_at timestamptz not null default now()
);

alter table pipeline enable row level security;
drop policy if exists "coordinator manages pipeline" on pipeline;
create policy "coordinator manages pipeline" on pipeline for all to authenticated
  using (is_coordinator()) with check (is_coordinator());

create or replace function pipeline_rank(s text) returns int language sql immutable as $$
  select case s when 'new' then 1 when 'contacted' then 2 when 'invited' then 3
    when 'visited' then 4 when 'applied' then 5 when 'joined' then 6 else 0 end
$$;

-- The stage a contact's own record already points to.
create or replace function pipeline_stage_for(s text) returns text language sql immutable as $$
  select case s when 'interested' then 'contacted' when 'visit_scheduled' then 'invited'
    when 'visit_attended' then 'visited' when 'applied' then 'applied'
    when 'joined_bni' then 'joined' when 'not_interested' then 'not_now' end
$$;

-- Automatic moves only go forward. Someone in Not Now comes back only on
-- real engagement (invited or further), and Not Interested parks anyone who
-- has not joined.
create or replace function pipeline_advance(p_contact uuid, p_target text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_target is null then return; end if;
  update pipeline set stage = p_target, stage_changed_at = now()
  where contact_id = p_contact and stage <> p_target and (
    (p_target = 'not_now' and stage <> 'joined')
    or (p_target <> 'not_now' and pipeline_rank(p_target) > pipeline_rank(stage)
        and (stage <> 'not_now' or pipeline_rank(p_target) >= 3))
  );
end $$;
revoke all on function pipeline_advance(uuid, text) from public, anon, authenticated;

create or replace function pipeline_on_contact_status()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.status is distinct from old.status then
    perform pipeline_advance(new.id, pipeline_stage_for(new.status));
  end if;
  return new;
end $$;
drop trigger if exists pipeline_contact_status on contacts;
create trigger pipeline_contact_status after update of status on contacts
  for each row execute function pipeline_on_contact_status();

create or replace function pipeline_on_visit()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'registered' then perform pipeline_advance(new.contact_id, 'invited');
  elsif new.status = 'attended' then perform pipeline_advance(new.contact_id, 'visited');
  end if;
  return new;
end $$;
drop trigger if exists pipeline_visit on visit_registrations;
create trigger pipeline_visit after insert or update of status on visit_registrations
  for each row execute function pipeline_on_visit();

-- Someone added today starts where they really are, not at New.
create or replace function pipeline_on_add()
returns trigger language plpgsql security definer set search_path = public as $$
declare s text;
begin
  if new.stage = 'new' then
    select pipeline_stage_for(status) into s from contacts where id = new.contact_id;
    if exists (select 1 from visit_registrations where contact_id = new.contact_id and status = 'registered')
       and coalesce(pipeline_rank(s), 0) < 3 then s := 'invited';
    end if;
    new.stage := coalesce(s, 'new');
  end if;
  return new;
end $$;
drop trigger if exists pipeline_add on pipeline;
create trigger pipeline_add before insert on pipeline
  for each row execute function pipeline_on_add();
