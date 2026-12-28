-- Migration 030: a shared pool of uncalled leads that callers claim in
-- batches. A lead belongs to one caller at a time, and the database hands
-- out batches one request at a time, so two callers never get the same
-- person or the same phone number. Safe to run again.

-- What can be claimed: nobody's, never contacted, not on Do Not Call, not
-- being worked in the admin pipeline, and no other record with the same
-- phone number already belongs to someone or has been contacted.
create or replace function lead_pool()
returns table (contact_id uuid, phone_key text, industry text, lead_temperature text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  with x as (
    select c.*, right(regexp_replace(coalesce(c.phone, ''), '\D', '', 'g'), 10) as k from contacts c
  ), taken as (
    select distinct k from x
    where assigned_to is not null or status <> 'uncontacted' or last_contacted_at is not null or dnc
  )
  select distinct on (x.k) x.id, x.k, x.industry, x.lead_temperature, x.created_at
  from x
  where x.k <> '' and not exists (select 1 from taken t where t.k = x.k)
    and not exists (select 1 from call_logs l where l.contact_id = x.id)
    and not exists (select 1 from pipeline p where p.contact_id = x.id)
  order by x.k, x.created_at, x.id
$$;
revoke all on function lead_pool() from public, anon, authenticated;

-- A caller's claimed leads that nobody has called yet.
create or replace function my_uncalled_leads()
returns setof uuid language sql stable security definer set search_path = public as $$
  select c.id from contacts c
  where c.assigned_to = auth.uid() and c.status = 'uncontacted' and c.last_contacted_at is null
    and c.follow_up_date is null and not c.dnc
    and not exists (select 1 from call_logs l where l.contact_id = c.id)
$$;
revoke all on function my_uncalled_leads() from public, anon, authenticated;

-- What the caller's screen shows above the queue.
create or replace function lead_pool_summary()
returns json language sql stable security definer set search_path = public as $$
  select case when exists (select 1 from profiles where id = auth.uid()) then json_build_object(
    'available', (select count(*) from lead_pool()),
    'holding', (select count(*) from my_uncalled_leads()),
    'limit', 50,
    'industries', (select coalesce(json_agg(json_build_object('industry', industry, 'count', n) order by industry), '[]'::json)
      from (select industry, count(*) as n from lead_pool() where industry is not null group by industry) i)
  ) end
$$;

-- Tops the caller up to 50 uncalled leads: hot, then warm, then categories
-- we're recruiting for, then oldest upload. Returns how many were added.
create or replace function claim_leads(p_industry text default null)
returns int language plpgsql security definer set search_path = public as $$
declare room int; added int;
begin
  if not exists (select 1 from profiles where id = auth.uid() and role = 'caller') then
    raise exception 'Only a caller can claim leads.';
  end if;
  -- One claim at a time: the second caller waits, then sees what the first took.
  perform pg_advisory_xact_lock(hashtext('claim_leads'));
  room := 50 - (select count(*) from my_uncalled_leads());
  if room <= 0 then return 0; end if;
  update contacts set assigned_to = auth.uid()
  where id in (
    select p.contact_id from lead_pool() p
    where p_industry is null or p.industry = p_industry
    order by
      case p.lead_temperature when 'hot' then 0 when 'warm' then 1 else 2 end,
      not exists (
        select 1 from open_categories o,
          unnest(string_to_array(o.name || ',' || coalesce(o.keywords, ''), ',')) as w(word)
        where trim(w.word) <> '' and p.industry ilike '%' || trim(w.word) || '%'
      ),
      p.created_at, p.contact_id
    limit room
  ) and assigned_to is null;
  get diagnostics added = row_count;
  return added;
end $$;

create or replace function release_leads()
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  perform pg_advisory_xact_lock(hashtext('claim_leads'));
  update contacts set assigned_to = null where id in (select my_uncalled_leads());
  get diagnostics n = row_count;
  return n;
end $$;

revoke all on function lead_pool_summary(), claim_leads(text), release_leads() from public, anon;
grant execute on function lead_pool_summary(), claim_leads(text), release_leads() to authenticated;
