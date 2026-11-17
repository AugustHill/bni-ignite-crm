# BNI Ignite Growth CRM

Derrick McKenzie's internal tool for growing BNI Ignite: a CRM for the paid
caller doing cold-call outreach to invite business owners to visit, plus a
GPS (Goals, Priorities, Strategies) 1-3-5 plan for the Growth Coordinator
role itself. Plain HTML/CSS/JS, no build step, same pattern as the Power
Plates and Dunedin Home Sales sites — the difference from those is this one
needs real logins, since the caller's view and the coordinator's view show
different, private data.

## Local preview

From the outer `Code` folder, use the `bni-ignite-crm` launch config
(already added to `.claude/launch.json`), or manually:

```
python -m http.server 8082 --directory bni-ignite-crm
```

Pages won't load any real data until the Supabase setup below is done —
until then you'll see a "not connected yet" message, which is expected.

## Setup (Supabase + Netlify)

### 1. Supabase (login + database)

- Create a **new, separate** Supabase project at supabase.com — don't reuse
  the Dunedin project, this is different data.
- SQL Editor → paste in `supabase/schema.sql` → Run. This creates every
  table (`profiles`, `contacts`, `call_logs`, `hours_log`, `gps_goal`,
  `gps_priorities`, `gps_actions`), the row-level security policies that
  separate what you see from what the caller sees, and seeds your goal (21
  → 35 members by 2027-08-13) and your three priorities. Edit the
  `gps_goal`/`gps_priorities` insert statements at the bottom of the file
  first if any of those numbers or titles need to change.
- Authentication → Users → **Add User**, just for yourself (your one
  bootstrap account — every other login gets created from the Team tab once
  you're in, see below). Copy your **User UID** after creating it.
- SQL Editor again → run this once, filling in the UID you just copied:

  ```sql
  insert into profiles (id, full_name, role, hourly_rate) values
    ('paste-your-own-uid-here', 'Derrick McKenzie', 'owner', null);
  ```

  (`owner` is the one-per-install tier — everything a `coordinator` can do,
  plus the private area described below. Any team member you add later from
  the Team tab is a `coordinator` or `caller`; `owner` isn't offered there
  on purpose.)
- Project Settings → API → copy the **Project URL**, **anon public key**,
  and **service_role key** (three values total, the service_role one is
  separate from and more powerful than the anon key — keep it secret).
  Project URL + anon key go into `js/supabase-config.js`. The service_role
  key does **not** go in any file that gets committed — see the Netlify
  environment variables step below instead.

### 1b. Password recovery setup (one-time, dashboard only, no SQL)

For "Forgot your password?" on the login page to actually deliver
someone to `account.html` instead of Supabase's default fallback page:

- Supabase dashboard → Authentication → URL Configuration
- Set **Site URL** to `https://bniignite.netlify.app`
- Under **Redirect URLs**, add `https://bniignite.netlify.app/**`

Supabase sends the actual reset email itself, no setup needed for that
part — it'll come from a generic Supabase address rather than a
BNI Ignite one, and may land in spam the first time, worth telling
Lisa/Daniel that if either of them ever uses it.

### 2. Netlify (hosting)

Live at **bni-ignite-crm.netlify.app**, continuous deployment from
`github.com/AugustHill/bni-ignite-crm` — every push to `main` auto-deploys.

Adding team members from the app (instead of the Supabase dashboard) needs
one function to run, which needs its own two environment variables (Site
configuration → Environment variables in the Netlify dashboard, not in any
file — this keeps the powerful service_role key out of the codebase and out
of chat):
- `SUPABASE_URL` — same value as in `js/supabase-config.js`
- `SUPABASE_SERVICE_ROLE_KEY` — the service_role key from Supabase's API
  settings (see step 1 above)

After adding those, a redeploy is needed for them to take effect — tell me
once they're set and I'll trigger one.

### 2b. Visitor emails (one-time setup)

Registering a guest sends them a real email automatically (welcome, date
change, cancellation, day-before reminder, thank-you). The emails go out
from a Gmail account made just for this (bniigniteinvite@gmail.com) through
a small Google Apps Script that acts as a mail relay, because a plain Gmail
address can't send through the usual email services and there is no
company domain to verify. Nothing in the app stores that Gmail password.

1. Sign in to Gmail as bniigniteinvite@gmail.com, then open
   script.google.com and create a **New project**.
2. Delete the starter code and paste in the contents of
   `apps-script/mail-relay.gs`.
3. Project Settings (gear icon) → **Script properties** → Add script
   property: name `RELAY_SECRET`, value any long random string you make up
   (it is a shared password between the script and the site).
4. Deploy → **New deployment** → type **Web app** → Execute as **Me**, Who
   has access **Anyone** → Deploy. Approve the Gmail permission prompt
   (Advanced → Go to project) the first time. Copy the **Web app URL**.
5. Netlify → Site configuration → Environment variables → add
   `MAIL_RELAY_URL` (the Web app URL) and `MAIL_RELAY_SECRET` (the same
   string from step 3).
6. Redeploy the site so the new variables load.

Calendar invitations: the welcome and date-change emails are preceded by a
real Google Calendar invitation (sent from the BNI Ignite account, with Yes /
No buttons). A date change replaces the old invite and a cancellation removes
it. This needs the script re-pasted from `apps-script/mail-relay.gs`, then
Deploy -> Manage deployments -> pencil -> Version: **New version** -> Deploy,
and approving the new Google Calendar permission. Until then the emails fall
back to the Add to Google Calendar button and .ics file, so nothing breaks.

Who is blind-copied: every visitor email except the day-before reminder
goes BCC to derrick.mckenzie@kw.com, to every other owner or coordinator
with a login, and to whoever registered the visitor (the caller, or an
admin). The addresses are the ones people log in with, looked up by the
Netlify function at send time (`bccRecipients()` in
`netlify/lib/visit-mail.js`), so a new admin is copied automatically and
nothing needs to be set up per person. The visitor is never in the BCC, the
list is de-duplicated and capped at 20, and if the lookup fails the email
still goes out, copying only Derrick. Replies still go to Derrick. Each
copy counts toward the Gmail relay's daily limit of about 100 recipients.

The day-before reminder is a scheduled Netlify function
(`netlify/functions/visit-reminders.js`, configured in `netlify.toml`). It
runs Tuesday mornings at 10am Eastern (9am in winter) and emails everyone
registered for the next day's Wednesday meeting who has not been reminded
yet. Anyone registered in the 12 hours before that run, or after it, gets
no separate reminder, their welcome email already covers it. A free Gmail account can send about 100 emails a
day through Apps Script, far more than this needs.

### 3. Catching up an already-running install

Run these once each, in order, in the SQL Editor — both are safe on a live
database, neither touches existing data beyond tagging ownership:

- `supabase/migration_002_team_and_personal_gps.sql` — makes GPS plans
  per-person instead of one shared plan.
- `supabase/migration_003_owner_role_and_private_space.sql` — adds the
  `owner` role tier and promotes your account to it by email, and adds the
  private to-do list. Skip this one if you haven't hit "owner" anywhere
  yet (older setups than 2026-08-14).
- `supabase/migration_004_todo_category_priority.sql` — adds category and
  priority to the private to-do list. Backfills any tasks you'd already
  added to Personal / Medium, nothing to lose.
- `supabase/migration_005_lead_temperature.sql` — adds a warm/cold
  descriptor to contacts. Backfills existing contacts to Cold.
- `supabase/migration_006_contact_creator_tracking.sql` — lets a caller
  add her own contacts (assigned to herself only), and tracks who added
  each contact. Existing contacts show as "Unknown" for who added them,
  there's no way to know that retroactively.
- `supabase/migration_007_contact_email.sql` — adds an optional email
  address to contacts, powering the "Email" button on each one.
- `supabase/migration_008_private_gps_plans.sql` — lets the owner create
  more than one GPS plan in the Private section (separate from, and
  doesn't touch, the one everyone gets from their role).
- `supabase/migration_009_call_scripts.sql` — adds the Script Book and
  seeds it with the three GRIP-method scripts (Cold Call, Warm Call,
  Voicemail). Everyone can read; only an administrator can edit.
- `supabase/migration_010_status_rename.sql` — renames `contacts.stage` to
  `contacts.status` and replaces the old 8-value list with a new 6-value
  one: Uncontacted, No Answer, Not Interested, Visit Scheduled, Visit
  Attended, Joined BNI. Existing contacts are remapped automatically
  (details in the migration file); the call-outcome trigger is updated to
  match.
- `supabase/migration_011_mailing_address.sql` — adds `mailing_address`
  and `additional_info` to contacts, both freeform text. Powers the CSV
  import wizard's Mailing Address and Additional Info column targets, and
  show up on a contact's expanded "View" row when present.
- `supabase/migration_012_business_name_optional.sql` — drops the
  `not null` constraint on `contacts.business_name`. Some uploaded files
  are personal contacts with no business attached; phone number is now
  the only field every contact is guaranteed to have.
- `supabase/migration_013_caller_edit_contacts.sql` — adds an update
  policy so a caller can edit her own assigned contacts' info fields
  (business name, phone, email, industry, mailing address, notes) from
  caller.html, the same fields the coordinator can already edit from
  admin.html. She previously had select and insert only, no update at
  all; the policy's "with check" stops her from reassigning a contact
  to someone else through it, and she still has no delete policy.
- `supabase/migration_014_follow_up_pool.sql` — adds `contacts.follow_up_date`
  and updates `apply_call_outcome()` to keep it synced from the latest
  logged call (including back to null if the latest call didn't set one).
  Powers the Follow-Up Pool tab in caller.html, which queries it directly
  instead of hunting through call_logs for the latest row per contact.
- `supabase/migration_015_hot_lead_and_queue_sort.sql` — adds "hot" as a
  third lead-temperature tier alongside warm/cold. The Industry filter and
  Sort by (name/lead type/status) controls on the caller's queue are
  client-side only, no schema change needed for those.
- `supabase/migration_016_open_categories_and_industry_casing.sql` — adds
  `open_categories` (the BNI categories currently being recruited for,
  managed from admin.html's Dashboard tab, shown with a fire icon on the
  caller's page) and title-cases every existing industry value already in
  contacts. Going forward, industry text is title-cased everywhere it's
  written (both add-contact forms, inline edits, CSV import) so the
  dropdown/filter doesn't fragment into casing duplicates.
- `supabase/migration_017_activity_log.sql` — adds `activity_log`, a
  meaningful-actions audit trail (not raw clicks): contact added/edited,
  a call logged, the Email link clicked. Anyone logs their own actions;
  only a coordinator can read them back. Append-only, no update or
  delete policy at all. Powers the new Activity tab in admin.html
  (filtered to the caller's actions specifically) and will power the
  planned digest email.
- `supabase/migration_018_phone_format.sql` — reformats every existing
  contact's phone number to xxx-xxx-xxxx (stripping a leading "1" country
  code if present). Anything that doesn't reduce to exactly 10 digits is
  left untouched rather than forced into a shape that might be wrong.
  Going forward, `formatPhone()` in `js/session.js` does the same on
  every write: both add-contact forms, inline edits, CSV import/paste.
- `supabase/migration_019_coordinator_edit_call_logs.sql` — adds update
  and delete policies so a coordinator can correct or remove a call_logs
  entry (there was no update or delete policy on that table at all
  before this, for anyone). The call-outcome trigger only runs on insert,
  so editing or deleting an entry does not touch the contact's current
  status. Fixing the status too, if needed, is a separate direct edit on
  its dropdown.
- `supabase/migration_020_last_contacted_and_sorting.sql` — adds
  `contacts.last_contacted_at`, backfilled from existing call_logs history
  and kept in sync going forward by the call-outcome trigger (using
  `greatest()` so a backdated call logged out of order can't regress it).
  Like status, it only updates when a call is logged, editing or deleting
  a past call_logs entry doesn't recompute it. Powers the new Last Called
  column and its sort in admin.html's Contacts table.
- `supabase/migration_021_tags.sql` — adds `tags` and `contact_tags`, a
  coordinator-managed label vocabulary (seeded with Interested and Not
  Interested) attachable to any number of contacts by either the
  coordinator or the caller assigned to that contact. Many-to-many on
  purpose, a contact can carry more than one at once. Powers the Tags
  card on the Contacts tab and the tag picker in both apps' Edit panels.
- `supabase/migration_022_interested_status.sql` — adds "Interested" as a
  status, between No Answer and Visit Scheduled. Closes a gap flagged
  back in migration_010: a "reached_conversation" call had no dedicated
  bucket and got folded into No Answer as a compromise; the call-outcome
  trigger now lands it on Interested instead, and existing contacts stuck
  at No Answer from that old compromise are backfilled to Interested (one
  already moved further along, or set deliberately by a coordinator, is
  left alone). Note this is a different thing from the Interested *tag*
  added in migration_021, a contact can have the status, the tag, both,
  or neither.
- `supabase/migration_023_visit_registrations.sql`: adds
  `visit_registrations` (who is registered to visit, for which Wednesday,
  and whether they attended, no-showed, or cancelled; a database check
  rejects any date that is not a Wednesday, and a partial unique index
  allows only one active registration per contact) and `visit_emails`, an
  append-only log of every email sent for a registration (written only by
  the Netlify functions, never by the browser). Coordinators manage all of
  it, a caller sees and manages only visitors for her own contacts.
- `supabase/migration_024_profession_vote.sql`: adds the profession vote
  tables (`vote_members` roster, `vote_submissions`, `vote_pledges`, and a
  one-row `vote_settings` open/closed switch). Owner-only policies, there
  is deliberately nothing readable by anonymous visitors: the public form
  goes through the `profession-vote` Netlify function instead.
- `supabase/migration_025_members_directory.sql`: turns the vote roster
  (`vote_members`, name kept so the live vote form is unaffected) into the
  chapter members directory by adding company, phone, category (the
  member's "seat") and keywords. Everyone signed in can read it (callers
  included), only coordinators and the owner can change it. Also adds
  "applied" as a contact status between Visit Attended and Joined BNI, and
  loads the 19 current members' details (safe to run again).
- `supabase/migration_026_dev_blog.sql`: adds `dev_posts` for the Dev Blog.
  Everyone logged in can read published posts, only the owner can write,
  edit or delete them and only the owner sees drafts. Starts out with the
  app's history so far (added only when the table is empty).

## How the pieces fit together

- **`index.html`** — the only login page. After signing in, it checks your
  role in `profiles` and sends you to `caller.html` or `admin.html`
  automatically. There's still no public sign-up page — every login gets
  created deliberately, either your one bootstrap account (above) or through
  the Team tab from here on. Has a "Forgot your password?" link (see the
  setup step above for the one-time Supabase configuration it needs).
- **`caller.html`** — her queue of assigned contacts, a log-a-call form
  (outcome, notes, optional follow-up date), her self-reported hours, and a
  link to her own GPS plan. Logging an outcome of "asked not to be called
  again" flags that contact DNC automatically and it drops out of her queue
  from then on — reversible only from your DNC tab, not from her side. An
  Edit button on each contact card lets her correct its info fields
  (business name, phone, email, industry, mailing address, notes), saving
  automatically as she leaves each field. She can't reassign a contact to
  someone else or delete one, only edit the ones already assigned to her.
  A second tab, Follow-Up Pool, lists just the contacts with a follow-up
  date set (from logging a call with one), soonest due first, overdue
  ones marked -- a focused list instead of scanning the whole queue. A
  contact can appear in both tabs at once and stays in sync either way.
  Your Queue also has an Industry filter and a Sort by control (name,
  lead type hot/warm/cold, or status), both client-side over whatever
  she's already loaded, no extra fetch per change. Logging a call now
  asks when it actually happened (defaults to right now, editable for
  catching up on a call from earlier), and opening a card's Edit panel
  also shows its full call history and a "last contacted" line, the same
  history admin.html already had. Above the tabs, a fire-icon banner
  lists whatever's currently in open_categories, hidden entirely when
  that list is empty. Each card's Edit panel also has the same Tags
  picker as admin.html (she can apply tags, not create new ones), and
  applied tags show on the card itself. Her Email button has the same
  meeting-invite template choice admin.html has, calendar-picked
  Wednesday, fixed 7:30 AM and address.
  She registers visitors from here too (needs migration 023 and the
  visitor email setup above): a Register Visitor button on every contact
  card, and a Register a Guest button for someone who is not in the list
  yet (which creates the contact, assigned to her). She picks the
  Wednesday on the same calendar popup, confirms the visitor's details
  (prefilled from the contact), and the welcome email goes out on its own
  with the meeting details, a Google Calendar button, a calendar file, and
  a short explanation of BNI. A registered contact shows "Registered for
  Wednesday, ..." on the card with Change date and Cancel, each of which
  emails the visitor too (the cancellation asks if they would like to
  reschedule). A third tab, No-Show Pool, lists contacts whose last
  registration was a no-show and nobody has followed up yet, with a Done
  following up button. The Visit Scheduled and Visit Attended statuses are
  set for her by these actions.
- **`admin.html`** — Dashboard (calling funnel, progress toward the
  35-member goal, and a Categories We're Recruiting For list you manage
  directly, add/remove, shown to the caller with a fire icon), Contacts
  (add one at a time, paste many at once, or
  upload a CSV file through the import wizard), DNC List, Hours & Pay
  (rate, hours, and amount owed per person), and **Team** (everyone with a
  login — edit name/role/rate inline, view anyone's GPS plan, add a new
  caller or administrator with a real working login on the spot), and
  **Activity**, a rolling log of what the caller has done (contacts
  added/edited, calls logged, Email links clicked), most recent first.
  A **Visitors** tab lists every registration (upcoming, attended,
  no-show, cancelled) with the Wednesday, who registered them, and which
  emails went out (a failed one shows a Send again link). Attendance is
  not tracked anywhere else, so after each meeting mark every visitor
  Attended (moves the contact to Visit Attended and sends the thank-you)
  or No-show (puts them in the caller's No-Show Pool). Past registrations
  not yet marked are flagged. A contact's Edit panel also shows its
  registration with Change date / Cancel, or a Register Visitor button.
  The owner sees an extra **Private** button in the header that no one
  else gets. A contact's call history (in its Edit panel) is editable
  and deletable from here too, for fixing a mistake or clearing out test
  data, each entry has its own Edit/Delete. The table also has two more
  columns, Date Added and Last Called, and clicking Business, Type,
  Status, Date Added, or Last Called sorts by that column (client-side,
  click again to reverse). Type and Status show as read-only badges in
  the row now, not dropdowns, editable from the Edit panel instead of
  the row, same as everything else. Clicking anywhere on a row (not just
  the Edit button) opens its panel, which also has a Tags picker; tag
  badges on the row itself wrap onto their own line so the row stays a
  fixed width instead of scrolling wider. A Tags card above Add a
  Contact manages which tags exist (add, remove), removing one strips it
  from every contact that had it. The Contacts card also has a business-
  name search box and tag filter chips (both client-side, combine with
  each other and with sorting), and the page itself runs wider than
  everywhere else in the app (1500px, other pages stay at 1100px) since
  this table has a lot to show at once. The leftmost column is a
  permanent row number, assigned once from creation order and cached in
  `contactSequenceMap`, so it never changes when the table is sorted or
  filtered differently, only when a contact is added (gets the next
  number) or deleted (later numbers shift down to fill the gap).
  - The Dashboard's Calling Funnel is joined by a Productivity &
    Conversion card: Calls/Hour and Conversations/Hour (both divide
    all-time totals by hours logged in hours_log), Show-Up Rate (Visit
    Attended over Visit Scheduled), Close Rate (Joined BNI over Visit
    Attended), and DNC Rate (dnc_requested calls over total calls). Any
    rate shows "–" instead of dividing by zero when there's not enough
    data yet.
  - A contact's Email button opens a choice: a blank email, or the
    meeting-invite template. The template fills in a fixed script
    (thank-you copy, BNI terminology, the KW Palm Harbor address) and a
    date picked from a real calendar popup where only Wednesdays are
    clickable, every other day is disabled, so the date and the fixed
    7:30 AM time can't come out wrong. Picking a date builds a mailto:
    link with the subject and body pre-filled and opens it, same
    no-real-send pattern the rest of the app's Email buttons use, the
    person still hits send themselves in their own mail client. The
    template text and address live in `MEETING_ADDRESS`/`MEETING_TIME`/
    `buildInviteMailto()` in `js/session.js`, shared with caller.html.
  - The CSV import wizard reads your file's header row and shows a
    dropdown next to each column (Business Name, Contact Name, First/Last
    Name, Phone Number, Email, Industry, Mailing Address, Additional Info,
    or Skip) with a best-effort guess already selected, so nothing gets
    imported until you've confirmed or corrected every column yourself.
    Multiple columns can map to Mailing Address (e.g. separate
    Street/City/State/Zip columns) or Additional Info, and get combined.
    After mapping there's a preview, an assign-to-caller step, and a
    duplicate-phone check (against both the file itself and existing
    contacts) before the final import.
- **`vote.html`** (public, no login, not linked from anywhere): the
  profession vote form. One shared link, each chapter member picks their
  name from the roster dropdown and enters up to three professions with a
  whole-dollar pledge for each (a pledge is a promise, collected only if
  someone in that profession is recruited). One submission per member,
  enforced in the database. It talks only to
  `netlify/functions/profession-vote.js`, which checks the roster, the
  open/closed switch, and the amounts before saving.
  The owner's **Profession Vote** tab in `admin.html` (hidden from
  everyone else, `js/vote-admin.js`) ranks professions by total dollars
  pledged. $0 entries are recorded but never ranked, spellings are grouped
  ignoring capitalization and punctuation, and a Combine button merges
  look-alikes ("Plumber" and "Plumbing") by setting `group_name` on those
  pledges (Ungroup undoes it). The tab also shows who has and hasn't
  submitted, lets the owner delete a submission so that member can redo
  it, delete one profession's entries (inside its Details), or clear all
  results at once (roster and open/closed setting stay), and has the
  open/closed switch. The roster itself now lives on the Members tab. The
  email asking members to vote is sent by the owner from his own mail
  client, the app sends nothing for this.
- **Chapter seats** (`js/seats.js`, `js/members-admin.js`): the **Members**
  tab in admin.html adds, edits and removes members (name, company, phone,
  seat, and optional "also matches" keywords). The caller sees the same list
  without edit buttons on her **Chapter Seats** tab, plus the open seats from
  the Dashboard's Categories We're Recruiting For. A prospect's industry is
  compared with each seat's category and keywords (whole words, ignoring
  capitals, punctuation and plural/-ing/-er endings): a hit shows a "Seat may
  be taken: Name (Seat)" pill on the caller's card and the admin Contacts
  row, and a heads-up inside the Register Visitor popup. A hit on an open
  category shows a flame "Open seat" pill instead, and the caller's queue
  now sorts "Open seats first" by default (taken seats last). Matching is
  only ever a warning for a person to judge, never a block, and the keywords
  field is how the owner tunes it when a seat is missed or over-flagged.
- **`updates.html`** (the Dev Blog, any logged-in role, `js/updates.js`):
  short "what's new" posts, newest first, each with a type (New, Improved,
  Fixed, Note), date and author. The header of admin.html and caller.html
  has a Dev Blog link that gets a small dot when there's a published post
  the person hasn't looked at yet (remembered per person in that browser,
  so it can come back on a new device). Only the owner sees the editor: new
  post, save as draft, publish, move back to drafts, edit, delete. Post text
  is plain: a blank line starts a paragraph, a line starting with "- " is a
  bullet, **two asterisks** make bold, web addresses become links, and any
  HTML typed into a post is shown as text rather than run. It is not
  public: you have to be logged in to read it.
- **`checkin.html`** (coordinators and owner, phone friendly, linked from the
  admin header): this Wednesday's guests, plus anyone from an earlier
  Wednesday not yet marked, each with big Attended and No-show buttons.
  Attended emails the thank-you, moves the contact to Visit Attended, and
  puts them in the caller's Follow-Up Pool for the next day (never pushing
  an earlier follow-up later, and leaving anyone who already applied or
  joined alone). The Visitors tab does the same and also has **Mark applied**
  for guests who attended; Applied is its own funnel step on the Dashboard.
- The Dashboard's goal card now counts members from the Members list (so
  people who leave, or who joined without going through the CRM, are
  counted right) and adds a pace line (`js/pace.js`): members still needed,
  one new member every N weeks, and, once a few guests have attended and one
  has joined, the guests per week needed at the chapter's own close rate
  versus the last four weeks.
- **`private.html`** — owner-only (enforced by RLS, not just a hidden
  button): a to-do list, a link to the owner's own role-based GPS plan,
  and a list of additional private GPS plans (create/delete here, each
  opens in `private-gps-plan.html?plan=<id>`).
- **`private-gps-plan.html`** — one additional private GPS plan's full
  1-3-5 editor (title, goal, 3 priorities × 5 strategies). Separate
  tables from the role-based GPS system, owner can have any number of
  these.
- **`scripts.html`** — the Script Book. Everyone can read it (linked from
  both `admin.html` and `caller.html`); only an administrator sees the
  edit fields and the Add a Script form.
- **`gps-plan.html`** — everyone's own 1-3-5: the goal at the top, then
  three priorities each broken into five strategies, fill in and check off
  as you go. Each person gets their own automatically the first time they
  open it. A coordinator can open anyone's via the "View GPS Plan" link on
  the Team tab — read-only, since it's that person's plan to fill in, not
  yours to edit for them.

## Not built yet, on purpose

Automated contact sourcing (Google Places API or a data provider like
Apollo) — you said you'd add contacts by hand to start, so the core system
came first. Say when you want to revisit this; it needs its own account/API
key setup on your end regardless of which route we take.
