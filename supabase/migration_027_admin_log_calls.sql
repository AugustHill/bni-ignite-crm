-- Migration 027: lets an admin (owner or coordinator) log a call on any
-- contact from the Contacts tab, the same way a caller logs one on her own
-- assigned contacts. Until now the only insert policy on call_logs required
-- the contact to be assigned to the person logging it. The call-outcome
-- trigger still updates the contact's status, DNC flag and follow-up date.
-- Safe to run more than once.

drop policy if exists "coordinator logs calls" on call_logs;
create policy "coordinator logs calls"
  on call_logs for insert
  to authenticated
  with check (is_coordinator() and caller_id = auth.uid());
