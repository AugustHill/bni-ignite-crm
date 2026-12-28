-- Run this once in your Supabase project's SQL Editor (Supabase dashboard
-- -> SQL Editor -> New Query -> paste -> Run). See README.md for the full
-- setup sequence (this file is one step of several).

-- ============================================================================
-- profiles: one row per app user (coordinator or caller), linked 1:1 to
-- Supabase's own auth.users. Created manually per README.md after you add
-- each person in Authentication -> Users, since the dashboard's "Add user"
-- form doesn't have a spot for role/name/rate.
-- ============================================================================
create table if not exists profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null,
  role text not null check (role in ('owner', 'coordinator', 'caller')),
  hourly_rate numeric(10,2),
  created_at timestamptz not null default now()
);

alter table profiles enable row level security;

-- security definer function so policies can check "is this user any kind
-- of admin" without the check itself recursing back into a profiles policy
-- (a classic RLS gotcha on self-referencing tables). Despite the name, this
-- returns true for 'owner' too -- owner is a superset of coordinator
-- everywhere except the owner's own private area (is_owner(), below), kept
-- as one function rather than updating every policy that references it.
create or replace function is_coordinator()
returns boolean
language sql
security definer
stable
as $$
  select exists (
    select 1 from profiles where id = auth.uid() and role in ('owner', 'coordinator')
  );
$$;

-- For the one tier that's genuinely owner-only: the private area, and
-- excluding the owner's own GPS plan from what other admins can read.
create or replace function is_owner()
returns boolean
language sql
security definer
stable
as $$
  select exists (select 1 from profiles where id = auth.uid() and role = 'owner');
$$;

create policy "read own profile or all if coordinator"
  on profiles for select
  to authenticated
  using (id = auth.uid() or is_coordinator());

create policy "coordinator manages all profiles"
  on profiles for all
  to authenticated
  using (is_coordinator())
  with check (is_coordinator());

-- ============================================================================
-- contacts: businesses to call. Coordinator has full access; a caller can
-- see and log against only the contacts assigned to her. Status mostly moves
-- forward automatically via the call_logs trigger below -- the coordinator
-- edits it directly for the later steps only she'd know about firsthand
-- (a visitor actually showing up, getting approved).
-- ============================================================================
create table if not exists contacts (
  id uuid primary key default gen_random_uuid(),
  business_name text,
  contact_name text,
  phone text not null,
  email text,
  industry text,
  mailing_address text,
  additional_info text,
  lead_temperature text not null default 'cold' check (lead_temperature in ('hot', 'warm', 'cold')),
  notes text,
  status text not null default 'uncontacted' check (status in (
    'uncontacted', 'no_answer', 'interested', 'not_interested',
    'visit_scheduled', 'visit_attended', 'applied', 'joined_bni'
  )),
  follow_up_date date,
  last_contacted_at timestamptz,
  dnc boolean not null default false,
  dnc_reason text,
  dnc_at timestamptz,
  assigned_to uuid references profiles(id),
  created_by uuid references profiles(id) default auth.uid(),
  source text not null default 'manual',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table contacts enable row level security;

create policy "coordinator full access to contacts"
  on contacts for all
  to authenticated
  using (is_coordinator())
  with check (is_coordinator());

create policy "caller reads her assigned contacts"
  on contacts for select
  to authenticated
  using (assigned_to = auth.uid());

create policy "caller adds contacts assigned to herself"
  on contacts for insert
  to authenticated
  with check (assigned_to = auth.uid());

-- The "with check" here is what stops a caller from reassigning a contact
-- to someone else via this policy -- after her update, the row still has
-- to belong to her or the write is rejected. She has no delete policy on
-- contacts at all, that stays coordinator-only.
create policy "caller updates her assigned contacts"
  on contacts for update
  to authenticated
  using (assigned_to = auth.uid())
  with check (assigned_to = auth.uid());

-- ============================================================================
-- call_logs: one row per call attempt. This is the caller's real write
-- surface -- she logs outcomes here rather than editing contacts directly,
-- and a trigger below rolls the outcome up into contacts.status/dnc so the
-- two can never disagree.
-- ============================================================================
create table if not exists call_logs (
  id uuid primary key default gen_random_uuid(),
  contact_id uuid not null references contacts(id) on delete cascade,
  caller_id uuid not null references profiles(id),
  outcome text not null check (outcome in (
    'no_answer', 'left_voicemail', 'reached_conversation', 'not_interested',
    'dnc_requested', 'accepted_invitation', 'callback_requested'
  )),
  notes text,
  follow_up_date date,
  called_at timestamptz not null default now()
);

alter table call_logs enable row level security;

create policy "coordinator reads all call logs"
  on call_logs for select
  to authenticated
  using (is_coordinator());

create policy "caller reads her own call logs"
  on call_logs for select
  to authenticated
  using (caller_id = auth.uid());

create policy "caller logs calls for her assigned contacts"
  on call_logs for insert
  to authenticated
  with check (
    caller_id = auth.uid()
    and exists (
      select 1 from contacts c
      where c.id = contact_id and c.assigned_to = auth.uid()
    )
  );

-- Lets a coordinator correct or remove a call log entry (mistakes, test
-- data from building this). Only fires on insert, so editing or deleting
-- one doesn't retroactively change the contact's current status -- that's
-- a separate, direct edit on the Status dropdown if it also needs fixing.
create policy "coordinator updates call logs"
  on call_logs for update
  to authenticated
  using (is_coordinator())
  with check (is_coordinator());

create policy "coordinator deletes call logs"
  on call_logs for delete
  to authenticated
  using (is_coordinator());

-- Applies a logged call's outcome to its parent contact: advances status,
-- and -- this is the DNC enforcement Derrick asked for -- the instant
-- "dnc_requested" is logged, the contact is flagged and drops out of the
-- caller's active queue (queue filtering happens in caller.html, keyed off
-- this same dnc flag). "reached_conversation" rolls up into "interested",
-- talked to them, nothing scheduled yet. contacts.follow_up_date always
-- mirrors the most recently logged call's follow_up_date (including back
-- to null if the latest call didn't set one), so the Follow-Up Pool tab can
-- query it directly instead of hunting through call_logs for the latest
-- row per contact.
create or replace function apply_call_outcome()
returns trigger
language plpgsql
security definer
as $$
begin
  update contacts set
    updated_at = now(),
    status = case new.outcome
      when 'reached_conversation' then 'interested'
      when 'not_interested' then 'not_interested'
      when 'dnc_requested' then 'not_interested'
      when 'accepted_invitation' then 'visit_scheduled'
      else case when status = 'uncontacted' then 'no_answer' else status end
    end,
    follow_up_date = new.follow_up_date,
    last_contacted_at = greatest(coalesce(last_contacted_at, new.called_at), new.called_at),
    dnc = case when new.outcome = 'dnc_requested' then true else dnc end,
    dnc_reason = case when new.outcome = 'dnc_requested'
      then coalesce(new.notes, 'Asked not to be called again') else dnc_reason end,
    dnc_at = case when new.outcome = 'dnc_requested' then now() else dnc_at end
  where id = new.contact_id;
  return new;
end;
$$;

drop trigger if exists on_call_logged on call_logs;
create trigger on_call_logged
  after insert on call_logs
  for each row execute function apply_call_outcome();

-- ============================================================================
-- hours_log: self-reported hours, entirely her own to add/edit/remove.
-- Coordinator sees everyone's; she sees and manages only her own.
-- ============================================================================
create table if not exists hours_log (
  id uuid primary key default gen_random_uuid(),
  caller_id uuid not null references profiles(id),
  work_date date not null,
  hours numeric(5,2) not null check (hours > 0 and hours <= 24),
  note text,
  created_at timestamptz not null default now()
);

alter table hours_log enable row level security;

create policy "coordinator reads all hours"
  on hours_log for select
  to authenticated
  using (is_coordinator());

create policy "caller manages her own hours"
  on hours_log for all
  to authenticated
  using (caller_id = auth.uid())
  with check (caller_id = auth.uid());

-- ============================================================================
-- open_categories: the BNI categories currently being recruited for, shown
-- with a fire icon on the caller's page so she knows what to prioritize.
-- Coordinator manages the list from admin.html; everyone reads it.
-- ============================================================================
create table if not exists open_categories (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  sort_order int not null default 0,
  created_at timestamptz not null default now()
);

alter table open_categories enable row level security;

create policy "everyone reads open categories"
  on open_categories for select
  to authenticated using (true);

create policy "coordinator manages open categories"
  on open_categories for all
  to authenticated
  using (is_coordinator())
  with check (is_coordinator());

-- ============================================================================
-- tags / contact_tags: a coordinator-managed label vocabulary (Interested,
-- Not Interested, and whatever else gets added), attachable to any number
-- of contacts by either the coordinator or the caller assigned to that
-- contact. Many-to-many on purpose -- a contact can carry more than one
-- tag at once.
-- ============================================================================
create table if not exists tags (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  created_at timestamptz not null default now()
);

create table if not exists contact_tags (
  contact_id uuid not null references contacts(id) on delete cascade,
  tag_id uuid not null references tags(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (contact_id, tag_id)
);

alter table tags enable row level security;
alter table contact_tags enable row level security;

create policy "everyone reads tags"
  on tags for select
  to authenticated using (true);

create policy "coordinator manages tags"
  on tags for all
  to authenticated
  using (is_coordinator())
  with check (is_coordinator());

create policy "coordinator manages all contact tags"
  on contact_tags for all
  to authenticated
  using (is_coordinator())
  with check (is_coordinator());

create policy "caller manages tags on her own contacts"
  on contact_tags for all
  to authenticated
  using (exists (select 1 from contacts c where c.id = contact_id and c.assigned_to = auth.uid()))
  with check (exists (select 1 from contacts c where c.id = contact_id and c.assigned_to = auth.uid()));

insert into tags (name) values ('Interested'), ('Not Interested') on conflict (name) do nothing;

-- ============================================================================
-- call_scripts: the Script Book. Everyone with a login can read; only an
-- administrator (coordinator or owner) adds/edits/deletes.
-- ============================================================================
create table if not exists call_scripts (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  body text not null,
  sort_order int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table call_scripts enable row level security;

create policy "everyone reads scripts"
  on call_scripts for select
  to authenticated using (true);

create policy "coordinator manages scripts"
  on call_scripts for all
  to authenticated
  using (is_coordinator())
  with check (is_coordinator());

-- ============================================================================
-- GPS (Goals, Priorities, Strategies) plans -- everyone's own 1-3-5, owned
-- per-person (owner_id). The app auto-creates a blank goal + 3 priorities +
-- 5 action slots each the first time a person opens gps-plan.html, so there's
-- no seed data to insert here. A coordinator can read (not edit) anyone's
-- plan; each person fully manages only their own.
-- ============================================================================
create table if not exists gps_goal (
  owner_id uuid primary key references profiles(id),
  goal_text text not null,
  starting_number int not null,
  target_number int not null,
  target_date date not null
);

create table if not exists gps_priorities (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references profiles(id),
  title text not null,
  sort_order int not null
);

create table if not exists gps_actions (
  id uuid primary key default gen_random_uuid(),
  priority_id uuid not null references gps_priorities(id) on delete cascade,
  text text not null default '',
  done boolean not null default false,
  sort_order int not null
);

alter table gps_goal enable row level security;
alter table gps_priorities enable row level security;
alter table gps_actions enable row level security;

create policy "owner manages own goal" on gps_goal for all
  to authenticated using (owner_id = auth.uid()) with check (owner_id = auth.uid());
create policy "coordinator reads non-owner goals" on gps_goal for select
  to authenticated using (
    is_coordinator() and not exists (
      select 1 from profiles p where p.id = gps_goal.owner_id and p.role = 'owner'
    )
  );

create policy "owner manages own priorities" on gps_priorities for all
  to authenticated using (owner_id = auth.uid()) with check (owner_id = auth.uid());
create policy "coordinator reads non-owner priorities" on gps_priorities for select
  to authenticated using (
    is_coordinator() and not exists (
      select 1 from profiles p where p.id = gps_priorities.owner_id and p.role = 'owner'
    )
  );

create policy "owner manages own actions" on gps_actions for all
  to authenticated
  using (exists (select 1 from gps_priorities p where p.id = priority_id and p.owner_id = auth.uid()))
  with check (exists (select 1 from gps_priorities p where p.id = priority_id and p.owner_id = auth.uid()));
create policy "coordinator reads non-owner actions" on gps_actions for select
  to authenticated using (
    is_coordinator() and not exists (
      select 1 from gps_priorities p
      join profiles pr on pr.id = p.owner_id
      where p.id = gps_actions.priority_id and pr.role = 'owner'
    )
  );

-- ============================================================================
-- private_todos -- owner-only, full stop. No owner_id column since there's
-- only ever one owner; per-row ownership would be pointless here.
-- ============================================================================
create table if not exists private_todos (
  id uuid primary key default gen_random_uuid(),
  text text not null,
  category text not null default 'Personal'
    check (category in ('BNI', 'Power Plates', 'Personal', 'Real Estate', 'Coaching Task')),
  priority text not null default 'medium' check (priority in ('high', 'medium', 'low')),
  done boolean not null default false,
  sort_order int not null default 0,
  created_at timestamptz not null default now()
);

alter table private_todos enable row level security;

create policy "owner only" on private_todos for all
  to authenticated using (is_owner()) with check (is_owner());

-- ============================================================================
-- private_gps_plans / private_gps_priorities / private_gps_actions --
-- additional, owner-only GPS plans beyond the one role-based plan every
-- person gets from gps_goal above. Unlike gps_goal, title-driven and not
-- tied to owner_id as a 1-per-person key, since the owner can have any
-- number of these.
-- ============================================================================
create table if not exists private_gps_plans (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  goal_text text,
  starting_number int,
  target_number int,
  target_date date,
  sort_order int not null default 0,
  created_at timestamptz not null default now()
);

create table if not exists private_gps_priorities (
  id uuid primary key default gen_random_uuid(),
  plan_id uuid not null references private_gps_plans(id) on delete cascade,
  title text not null default '',
  sort_order int not null
);

create table if not exists private_gps_actions (
  id uuid primary key default gen_random_uuid(),
  priority_id uuid not null references private_gps_priorities(id) on delete cascade,
  text text not null default '',
  done boolean not null default false,
  sort_order int not null
);

alter table private_gps_plans enable row level security;
alter table private_gps_priorities enable row level security;
alter table private_gps_actions enable row level security;

create policy "owner only" on private_gps_plans for all
  to authenticated using (is_owner()) with check (is_owner());
create policy "owner only" on private_gps_priorities for all
  to authenticated using (is_owner()) with check (is_owner());
create policy "owner only" on private_gps_actions for all
  to authenticated using (is_owner()) with check (is_owner());

-- ============================================================================
-- activity_log: a meaningful-actions audit trail (not raw clicks) --
-- contact added/edited/deleted, a call logged, the Email link clicked.
-- Anyone logs their own actions as they happen; only a coordinator can read
-- it back (the admin-side "what did the caller do" dashboard, and later
-- the source data for the daily digest email). contact_label is a snapshot
-- of the contact's name at the time, not a live join, so the log still
-- reads correctly after a contact is deleted. Append-only: no update or
-- delete policy at all, on purpose.
-- ============================================================================
create table if not exists activity_log (
  id uuid primary key default gen_random_uuid(),
  actor_id uuid not null references profiles(id),
  action text not null,
  contact_id uuid references contacts(id) on delete set null,
  contact_label text,
  details text,
  created_at timestamptz not null default now()
);

alter table activity_log enable row level security;

create policy "anyone logs their own actions"
  on activity_log for insert
  to authenticated
  with check (actor_id = auth.uid());

create policy "coordinator reads activity log"
  on activity_log for select
  to authenticated
  using (is_coordinator());

-- ============================================================================
-- visit_registrations / visit_emails: visitors registered to attend a
-- Wednesday meeting, and a log of every email sent about it. meeting_date is
-- checked to be a Wednesday in the database itself. A contact can have only
-- one active ('registered') registration at a time (partial unique index);
-- moving to another Wednesday edits that row and remembers the old date in
-- previous_meeting_date. visit_emails is written only by the Netlify
-- functions (service role), there's no insert policy for logged-in users.
-- ============================================================================
create table if not exists visit_registrations (
  id uuid primary key default gen_random_uuid(),
  contact_id uuid not null references contacts(id) on delete cascade,
  meeting_date date not null check (extract(dow from meeting_date) = 3),
  previous_meeting_date date,
  status text not null default 'registered'
    check (status in ('registered', 'attended', 'no_show', 'cancelled')),
  first_name text not null,
  last_name text,
  company text,
  phone text,
  email text not null,
  category text,
  registered_by uuid references profiles(id) default auth.uid(),
  registered_by_name text,
  reminder_sent_at timestamptz,
  followed_up_at timestamptz,
  status_changed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create unique index if not exists one_active_registration_per_contact
  on visit_registrations (contact_id) where status = 'registered';
create index if not exists visit_registrations_meeting_date_idx
  on visit_registrations (meeting_date);

create or replace function touch_visit_registration()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  if new.status is distinct from old.status then
    new.status_changed_at = now();
  end if;
  return new;
end;
$$;

drop trigger if exists visit_registration_touch on visit_registrations;
create trigger visit_registration_touch
  before update on visit_registrations
  for each row execute function touch_visit_registration();

create table if not exists visit_emails (
  id uuid primary key default gen_random_uuid(),
  registration_id uuid not null references visit_registrations(id) on delete cascade,
  kind text not null
    check (kind in ('welcome', 'date_change', 'cancellation', 'reminder', 'thank_you')),
  to_email text not null,
  status text not null check (status in ('sent', 'failed')),
  error text,
  sent_by uuid references profiles(id),
  created_at timestamptz not null default now()
);

create index if not exists visit_emails_registration_idx on visit_emails (registration_id);

alter table visit_registrations enable row level security;
alter table visit_emails enable row level security;

create policy "coordinator manages visit registrations"
  on visit_registrations for all
  to authenticated
  using (is_coordinator())
  with check (is_coordinator());

create policy "caller reads her visit registrations"
  on visit_registrations for select
  to authenticated
  using (exists (select 1 from contacts c where c.id = contact_id and c.assigned_to = auth.uid()));

create policy "caller registers visitors for her contacts"
  on visit_registrations for insert
  to authenticated
  with check (
    registered_by = auth.uid()
    and exists (select 1 from contacts c where c.id = contact_id and c.assigned_to = auth.uid())
  );

create policy "caller updates her visit registrations"
  on visit_registrations for update
  to authenticated
  using (exists (select 1 from contacts c where c.id = contact_id and c.assigned_to = auth.uid()))
  with check (exists (select 1 from contacts c where c.id = contact_id and c.assigned_to = auth.uid()));

create policy "coordinator reads visit emails"
  on visit_emails for select
  to authenticated
  using (is_coordinator());

create policy "caller reads emails on her visit registrations"
  on visit_emails for select
  to authenticated
  using (exists (
    select 1 from visit_registrations r
    join contacts c on c.id = r.contact_id
    where r.id = registration_id and c.assigned_to = auth.uid()
  ));

-- Profession vote (migration 024): see supabase/migration_024_profession_vote.sql for the design notes.
create table if not exists vote_members (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  created_at timestamptz not null default now()
);

create unique index if not exists vote_members_name_unique on vote_members (lower(name));

create table if not exists vote_submissions (
  id uuid primary key default gen_random_uuid(),
  member_id uuid not null unique references vote_members(id) on delete cascade,
  submitted_at timestamptz not null default now()
);

create table if not exists vote_pledges (
  id uuid primary key default gen_random_uuid(),
  submission_id uuid not null references vote_submissions(id) on delete cascade,
  slot smallint not null check (slot between 1 and 3),
  profession text not null,
  amount integer not null default 0 check (amount >= 0 and amount <= 1000000),
  group_name text,
  unique (submission_id, slot)
);

create table if not exists vote_settings (
  id smallint primary key default 1 check (id = 1),
  is_open boolean not null default true
);

insert into vote_settings (id, is_open) values (1, true) on conflict (id) do nothing;

alter table vote_members enable row level security;
alter table vote_submissions enable row level security;
alter table vote_pledges enable row level security;
alter table vote_settings enable row level security;

create policy "owner manages vote members"
  on vote_members for all
  to authenticated using (is_owner()) with check (is_owner());

create policy "owner manages vote submissions"
  on vote_submissions for all
  to authenticated using (is_owner()) with check (is_owner());

create policy "owner manages vote pledges"
  on vote_pledges for all
  to authenticated using (is_owner()) with check (is_owner());

create policy "owner manages vote settings"
  on vote_settings for all
  to authenticated using (is_owner()) with check (is_owner());

-- Chapter members directory + Applied status (migration 025): see supabase/migration_025_members_directory.sql
alter table vote_members add column if not exists company text;
alter table vote_members add column if not exists phone text;
alter table vote_members add column if not exists category text;
alter table vote_members add column if not exists keywords text;

drop policy if exists "everyone signed in reads the chapter roster" on vote_members;
create policy "everyone signed in reads the chapter roster"
  on vote_members for select
  to authenticated
  using (true);

drop policy if exists "coordinators manage the chapter roster" on vote_members;
create policy "coordinators manage the chapter roster"
  on vote_members for all
  to authenticated
  using (is_coordinator())
  with check (is_coordinator());

alter table contacts drop constraint if exists contacts_status_check;
alter table contacts add constraint contacts_status_check check (status in (
  'uncontacted', 'no_answer', 'interested', 'not_interested',
  'visit_scheduled', 'visit_attended', 'applied', 'joined_bni'
));

with roster (name, company, phone, category, keywords) as (
  values
    ('Brian Forrester', 'Top Flite Home Loans', '813-361-6350', 'Mortgage Banker', 'mortgage, mortgage broker, loan officer, home loan, lender'),
    ('Piers Barnard', 'Ambrose Inspections', '727-637-3232', 'Home Inspector', 'home inspection, home inspector, inspector, inspection'),
    ('Thomas Temeyer', 'TSG Financial', '727-610-8116', 'Financial Advisor', 'financial advisor, financial planner, financial planning, wealth management, investment advisor'),
    ('Nicole Powell', 'Distinct Title Services', '727-309-6020', 'Title', 'title company, title agency, title services, escrow'),
    ('Kristina Celata', 'Air Zero', '727-404-0286', 'HVAC', 'hvac, air conditioning, heating and cooling, ac repair, furnace'),
    ('Derrick McKenzie', 'Derrick McKenzie PA', '440-752-9616', 'Residential Realtor', 'realtor, real estate agent, real estate broker, realty, real estate'),
    ('Kristin Karbowski', 'The Nurse Lawyer', '813-956-8515', 'Personal Injury Law', 'personal injury, injury attorney, injury lawyer, accident attorney, accident lawyer'),
    ('Jovan Johannason', 'Ferman Automotive Group', '727-686-5844', 'Commercial Fleet Sales', 'fleet sales, fleet, commercial vehicles, car dealership, auto dealership, car dealer, auto dealer'),
    ('Peter May', 'Safeway Pest Defense', '727-297-9606', 'Pest Control', 'pest control, pest, exterminator, extermination, termite'),
    ('Justin Levey', 'Edgewater Insurance', '727-512-7741', 'Residential P&C Insurance', 'insurance agent, insurance agency, home insurance, homeowners insurance, auto insurance, property and casualty'),
    ('Daniel Ruiz', 'Saint Petersburg Bookkeeping', '727-248-5325', 'Bookkeeping', 'bookkeeper, bookkeeping, book keeping'),
    ('George Linardos', 'Coastal Edge Property Solution', '727-628-3469', 'Handyman', 'handyman, handy man, home repair, property maintenance, home maintenance'),
    ('Yuri Yarmolchik', 'Purple Painting', '813-638-4663', 'Painting', 'painter, painting, painting contractor, house painter'),
    ('Will Poore', 'American Family Roofing', '321-290-7175', 'Residential Roofing', 'roofing, roofer, roof repair, roof replacement, roofing contractor'),
    ('Mia Bach', 'Bach Chiropractic and Acupuncture', '727-386-8229', 'Chiropractor', 'chiropractor, chiropractic, acupuncture, acupuncturist'),
    ('Jason Beninati', 'Manns Electric', '727-241-3205', 'Electrician', 'electrician, electrical contractor, electrical services, electrical'),
    ('Annette Slavik', 'Prodigy Complete IT Solutions', '727-756-8407', 'IT Solutions', 'it services, it support, managed it, managed services, computer repair, tech support, cybersecurity'),
    ('Steven Kustov', 'Flat6 Solutions', '727-743-2359', 'Web Design', 'web design, web designer, web developer, web development, website design, website development, website'),
    ('Angela Howard', 'Wilson Contracting LLC', '859-398-5811', 'General Contractor', 'general contractor, remodeling, home remodeling, renovation, construction, home builder')
),
updated as (
  update vote_members m
  set company = r.company, phone = r.phone, category = r.category, keywords = r.keywords
  from roster r
  where lower(m.name) = lower(r.name)
  returning m.id
)
insert into vote_members (name, company, phone, category, keywords)
select r.name, r.company, r.phone, r.category, r.keywords
from roster r
where not exists (select 1 from vote_members m where lower(m.name) = lower(r.name));

-- Dev Blog (migration 026): see supabase/migration_026_dev_blog.sql
create table if not exists dev_posts (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  body text not null,
  category text not null default 'new' check (category in ('new', 'improved', 'fixed', 'note')),
  published boolean not null default true,
  published_at timestamptz not null default now(),
  author_id uuid references profiles(id) default auth.uid(),
  author_name text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists dev_posts_published_at_idx on dev_posts (published_at desc);

create or replace function touch_dev_post()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists dev_post_touch on dev_posts;
create trigger dev_post_touch
  before update on dev_posts
  for each row execute function touch_dev_post();

alter table dev_posts enable row level security;

drop policy if exists "everyone signed in reads published posts" on dev_posts;
create policy "everyone signed in reads published posts"
  on dev_posts for select
  to authenticated
  using (published or is_owner());

drop policy if exists "owner writes posts" on dev_posts;
create policy "owner writes posts"
  on dev_posts for all
  to authenticated
  using (is_owner())
  with check (is_owner());

with seed (title, body, category, published_at) as (
  values
    ($b$Welcome to the Dev Blog$b$, $b$This page is where updates to the Growth CRM get posted, so everyone who uses it can see what is new without having to ask.

- The newest updates are at the top.
- A small dot appears next to Dev Blog in the top menu whenever there is something you have not read yet.
- Questions or ideas? Tell Derrick.$b$, 'note', '2026-11-08 23:00:00+00'),
    ($b$Chapter Seats, plus a warning before you invite someone whose seat is taken$b$, $b$Everyone can now see who is in the chapter and which category (seat) each member holds.

- Callers: open the new **Chapter Seats** tab on your page. It lists every member with their company and phone number, and the open seats we are recruiting for.
- If a prospect looks like a seat that is already taken, their card shows a "Seat may be taken" tag with the member's name. BNI allows one member per category, so check with Derrick before inviting them.
- Prospects in a category we are recruiting for get a flame "Open seat" tag, and your queue now starts with them ("Open seats first" is the new default sort).
- Registering a visitor shows the same heads-up inside the popup.

The tags are a guide, not a rule. If one looks wrong, tell Derrick and he can adjust it.$b$, 'new', '2026-11-08 20:00:00+00'),
    ($b$Guest check-in, next-day follow-ups, and an Applied step$b$, $b$After each meeting, a coordinator can open **Check-In** from the top menu and tap Attended or No-show for each guest.

- **Attended:** the guest gets a thank-you email, and they show up in the caller's Follow-Up Pool the next day, so the follow-up call happens while the visit is fresh.
- **No-show:** the guest goes into the caller's No-Show Pool to be invited again.
- There is a new **Applied** status between Visit Attended and Joined BNI, so we can see who has started an application. Coordinators set it with Mark applied on the Visitors tab.$b$, 'new', '2026-11-08 19:00:00+00'),
    ($b$Dashboard goal now counts real members, with a pace line$b$, $b$The member count on the coordinator Dashboard now comes from the Members list, so it stays right when someone joins or leaves.

Under the progress bar there is a new pace line. It shows how many more members we need, how often we need to add one to hit the goal date, and, once there is enough history, how many guests per week that takes at our own close rate.$b$, 'improved', '2026-11-08 18:00:00+00'),
    ($b$Profession vote for chapter members$b$, $b$Chapter members can now tell us which professions they most want to see join, and how much they would pledge toward recruiting each one.

- Members use one shared link and pick their name from a list. No login needed.
- A pledge is a promise, collected only if someone in that profession joins the chapter. A pledge of $0 is recorded but does not count.
- Only Derrick sees the results, ranked by total dollars pledged.$b$, 'new', '2026-11-07 17:00:00+00'),
    ($b$Register a Visitor, with automatic emails$b$, $b$Callers can now register a guest for a specific Wednesday right from their page.

- Click **Register Visitor** on a contact card, or **Register a Guest** for someone who is not in the list yet. Pick the Wednesday and confirm their details.
- The guest gets a welcome email with the time, address, parking, dress code, and a button to add the meeting to their Google Calendar. Derrick is copied.
- Need to move the date or cancel? **Change date** and **Cancel** are on the contact's card, and the guest is emailed either way.
- The day before, the guest gets a reminder email.
- Guests who did not show up appear in your new **No-Show Pool** tab so you can invite them again. Click Done following up when you are finished.$b$, 'new', '2026-10-25 16:00:00+00'),
    ($b$Row numbers and a Productivity card$b$, $b$Contacts are now numbered from top to bottom, and the numbers do not change when you sort or filter.

The coordinator Dashboard also has a new **Productivity & Conversion** card: calls per hour, conversations per hour, show-up rate, close rate, and DNC rate.$b$, 'new', '2026-09-28 16:00:00+00'),
    ($b$Interested status, and phone numbers on one line$b$, $b$There is a new **Interested** status for people who had a real conversation and are open to visiting but do not have a date yet.

Phone numbers also stay on one line now in the Contacts table.$b$, 'new', '2026-09-27 16:00:00+00'),
    ($b$Meeting-invite emails, tags, search, and a simpler Contacts table$b$, $b$- The Email button now offers **Invite to a Meeting**. It fills in the standard invite (Wednesday at 7:30 AM, the Palm Harbor address, bring business cards). You pick the date on a calendar where only Wednesdays can be chosen.
- Click anywhere on a contact's row to open its details. No more scrolling sideways to find Edit.
- **Tags** label contacts, like Interested or Not Interested. Coordinators create tags, and callers and coordinators can both apply them. Coordinators can filter by tag and search by business name.$b$, 'new', '2026-09-22 16:00:00+00'),
    ($b$Sort the Contacts table by any column$b$, $b$On the coordinator Contacts tab, click Business, Type, Status, Date Added, or Last Called to sort by that column. Click again to reverse the order.$b$, 'improved', '2026-09-21 16:00:00+00'),
    ($b$Phone formatting, and fixable call history$b$, $b$Phone numbers are now formatted like 727-555-0100 everywhere, including numbers that were already in the system.

Coordinators can also edit or delete a call log entry to fix a mistake.$b$, 'improved', '2026-09-17 16:00:00+00'),
    ($b$A big round of caller tools$b$, $b$- **Follow-Up Pool:** a tab listing everyone with a follow-up date, soonest first, with overdue ones marked.
- **Edit your own contacts:** callers can correct contact information right on their cards.
- **Hot, Warm, Cold:** contacts carry a lead type, and your queue can be sorted by it or filtered by industry.
- **Categories we are recruiting for** appear at the top of your page with a flame.
- **Call history** shows on each card, and you can log a call that happened earlier with its real date and time.
- Coordinators also got an **Activity** tab showing what callers have been doing.$b$, 'new', '2026-09-16 16:00:00+00'),
    ($b$CSV import wizard$b$, $b$Coordinators can upload a spreadsheet of contacts. The wizard asks what each column is, shows a preview, lets you choose who the contacts are assigned to, and checks for duplicate phone numbers before importing.$b$, 'new', '2026-09-07 16:00:00+00'),
    ($b$Script Book$b$, $b$A **Script Book** is now linked at the top of every page, with call scripts to read from. Everyone can read it, and coordinators can edit it.$b$, 'new', '2026-08-24 16:00:00+00'),
    ($b$The Growth CRM is live$b$, $b$Everyone has their own login. Callers see their own list and log calls, hours, and notes. Coordinators see everything and manage the team.

Each person also has their own GPS plan (Goals, Priorities, Strategies) to fill in and check off.$b$, 'note', '2026-08-14 16:00:00+00')
)
insert into dev_posts (title, body, category, published_at)
select title, body, category, published_at::timestamptz
from seed
where not exists (select 1 from dev_posts);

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
