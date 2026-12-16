-- Migration 028: holiday party RSVPs. Anyone with the link
-- (bniignite.netlify.app/party) fills in the public RSVP form (party.html).
-- The form never touches this table directly: it goes through the party-rsvp
-- Netlify function (service role), so there are deliberately no policies for
-- anonymous visitors. Owners and coordinators can read and delete RSVPs from
-- the Party RSVPs tab in admin.html.
--
-- One RSVP per email address (unique email, stored lowercase). Sending the
-- form again with the same email updates that RSVP instead of adding a second.
-- Run this once in the Supabase SQL Editor.

create table if not exists party_rsvps (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  email text not null unique,
  phone text,
  guests smallint not null default 1 check (guests between 1 and 10),
  notes text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table party_rsvps enable row level security;

create policy "coordinators read party rsvps"
  on party_rsvps for select
  to authenticated using (is_coordinator());

create policy "coordinators delete party rsvps"
  on party_rsvps for delete
  to authenticated using (is_coordinator());
