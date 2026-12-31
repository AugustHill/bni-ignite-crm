// Backs the public visitor sign-up page (visit.html). No login. A guest picks a
// Wednesday and enters their details; this saves them as a contact (or finds
// them by phone or email), registers the visit, and sends the usual welcome
// email and calendar invitation.
//
// The page is open to anyone, so this never overwrites what staff already have
// on a contact (only blank fields are filled), never moves someone else's
// registration, and stops after a burst of sign-ups so it can't be used to
// flood inboxes.

const mail = require('../lib/visit-mail');

const EMAIL_RE = /^[^\s@<>"',;]+@[^\s@<>"',;]+\.[^\s@<>"',;]{2,}$/;
const LINK_RE = /(https?:|www\.|<|>)/i;
const MAX_PER_HOUR = 30;
const WEEKS_AHEAD = 20;
const SEND_TIMEOUT_MS = 8000;

function reply(statusCode, body) {
  return { statusCode, headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' }, body: JSON.stringify(body) };
}

const clean = (s) => String(s == null ? '' : s).replace(/\s+/g, ' ').trim();
const q = (s) => encodeURIComponent(s);

function formatPhone(raw) {
  let d = String(raw || '').replace(/\D/g, '');
  if (d.length === 11 && d.startsWith('1')) d = d.slice(1);
  return d.length === 10 ? `${d.slice(0, 3)}-${d.slice(3, 6)}-${d.slice(6)}` : null;
}

// Typed all lowercase ("real estate") becomes "Real Estate"; anything with
// its own capitals is left as typed.
const tidy = (s) => (s === s.toLowerCase() ? s.replace(/\b[a-z]/g, (c) => c.toUpperCase()) : s);

// The Wednesdays a guest can pick: after today (Eastern), the next several.
function openDates(today) {
  let d = mail.addDaysISO(today, 1);
  while (new Date(`${d}T12:00:00Z`).getUTCDay() !== 3) d = mail.addDaysISO(d, 1);
  return Array.from({ length: WEEKS_AHEAD }, (_, i) => mail.addDaysISO(d, i * 7));
}

function validate(raw, today) {
  const p = raw || {};
  const v = {
    date: clean(p.date),
    first: tidy(clean(p.first)),
    last: tidy(clean(p.last)),
    company: clean(p.company),
    category: tidy(clean(p.category)),
    phone: formatPhone(p.phone),
    email: clean(p.email).toLowerCase(),
    invitedBy: clean(p.invitedBy),
  };
  if (!openDates(today).includes(v.date)) return { error: 'Choose one of the Wednesdays in the list.' };
  if (!v.first || !v.last) return { error: 'Please enter your first and last name.' };
  if (v.first.length > 40 || v.last.length > 40) return { error: 'That name is too long.' };
  if (!v.company) return { error: 'Please enter your business name.' };
  if (!v.category) return { error: 'Please tell us what you do.' };
  if (v.company.length > 80 || v.category.length > 60 || v.invitedBy.length > 60) return { error: 'One of those answers is too long.' };
  if ([v.first, v.last, v.company, v.category, v.invitedBy].some((s) => LINK_RE.test(s))) return { error: 'Please leave out web links and the < > characters.' };
  if (!v.phone) return { error: 'Please enter a 10 digit phone number.' };
  if (v.email.length > 120 || !EMAIL_RE.test(v.email)) return { error: 'Please enter a valid email address.' };
  return { guest: v };
}

const FAILED = "Your sign-up couldn't be saved. Please try again in a moment.";
const already = () => `You're already signed up to visit. To change anything, text ${mail.MEETING.textNumber}.`;

async function must(path, options) {
  const res = await mail.sb(path, options);
  if (!res.ok) {
    const err = new Error(`${path.split('?')[0]} ${res.status} ${JSON.stringify(res.body).slice(0, 200)}`);
    err.code = res.body && res.body.code;
    throw err;
  }
  return res.body;
}

const write = (method, body) => ({ method, headers: { Prefer: 'return=representation' }, body: JSON.stringify(body) });

async function findContact(guest) {
  const select = 'id,contact_name,business_name,email,industry,status,lead_temperature,additional_info';
  const byPhone = await must(`contacts?phone=eq.${q(guest.phone)}&select=${select}&order=created_at&limit=1`);
  if (byPhone.length) return byPhone[0];
  // ilike with the wildcards escaped is a case-blind exact match.
  const pattern = guest.email.replace(/[\\%_*]/g, '\\$&');
  const byEmail = await must(`contacts?email=ilike.${q(pattern)}&select=${select}&order=created_at&limit=1`);
  return byEmail[0] || null;
}

async function saveContact(guest, existing) {
  const fullName = `${guest.first} ${guest.last}`;
  const note = guest.invitedBy ? `Signed up online. Invited by ${guest.invitedBy}.` : 'Signed up online.';
  if (!existing) {
    const rows = await must('contacts', write('POST', {
      contact_name: fullName, business_name: guest.company, phone: guest.phone, email: guest.email,
      industry: guest.category, status: 'visit_scheduled', lead_temperature: 'warm',
      additional_info: note, source: 'website',
    }));
    return rows[0].id;
  }
  const changes = {};
  if (!existing.contact_name) changes.contact_name = fullName;
  if (!existing.business_name) changes.business_name = guest.company;
  if (!existing.email) changes.email = guest.email;
  if (!existing.industry) changes.industry = guest.category;
  if (['uncontacted', 'no_answer', 'interested'].includes(existing.status)) changes.status = 'visit_scheduled';
  if (existing.lead_temperature === 'cold') changes.lead_temperature = 'warm';
  const info = existing.additional_info || '';
  if (!info.includes(note) && info.length < 2000) changes.additional_info = info ? `${info}\n${note}` : note;
  if (Object.keys(changes).length) await must(`contacts?id=eq.${existing.id}`, write('PATCH', changes));
  return existing.id;
}

// Returns { status, body }.
async function signUp(guest) {
  const since = new Date(Date.now() - 60 * 60 * 1000).toISOString();
  const recent = await must(`visit_registrations?registered_by=is.null&created_at=gt.${q(since)}&select=id&limit=${MAX_PER_HOUR}`);
  if (recent.length >= MAX_PER_HOUR) {
    return { status: 429, body: { error: `We're getting a lot of sign-ups right now. Please try again later, or text ${mail.MEETING.textNumber}.` } };
  }

  const contact = await findContact(guest);
  const emailPattern = guest.email.replace(/[\\%_*]/g, '\\$&');
  const newest = async (filter) => (await must(`visit_registrations?status=eq.registered&${filter}&select=*&order=created_at.desc&limit=1`))[0];
  const active = (contact && await newest(`contact_id=eq.${contact.id}`)) || await newest(`email=ilike.${q(emailPattern)}`);

  if (active) {
    // Only the same email address may move its own visit to another date.
    const same = String(active.email).toLowerCase() === guest.email;
    if (!same || active.meeting_date === guest.date) return { status: 409, body: { error: already() } };
    const moved = (await must(`visit_registrations?id=eq.${active.id}`, write('PATCH', {
      meeting_date: guest.date, previous_meeting_date: active.meeting_date, reminder_sent_at: null,
    })))[0];
    const result = await mail.deliver(moved, 'date_change', { timeoutMs: SEND_TIMEOUT_MS });
    return { status: 200, body: { ok: true, moved: true, emailed: result.ok } };
  }

  const contactId = await saveContact(guest, contact);
  let reg;
  try {
    reg = (await must('visit_registrations', write('POST', {
      contact_id: contactId, meeting_date: guest.date, first_name: guest.first, last_name: guest.last,
      company: guest.company, phone: guest.phone, email: guest.email, category: guest.category,
    })))[0];
  } catch (err) {
    if (err.code === '23505') return { status: 409, body: { error: already() } };
    throw err;
  }
  const result = await mail.deliver(reg, 'welcome', { timeoutMs: SEND_TIMEOUT_MS });
  return { status: 200, body: { ok: true, emailed: result.ok } };
}

exports.handler = async (event) => {
  const { SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY } = process.env;
  if (!SUPABASE_URL || !SUPABASE_SERVICE_ROLE_KEY) return reply(500, { error: 'This page is not configured yet.' });

  if (event.httpMethod === 'GET') return reply(200, { dates: openDates(mail.todayET()) });
  if (event.httpMethod !== 'POST') return reply(405, { error: 'Method not allowed.' });
  if ((event.body || '').length > 3000) return reply(413, { error: 'That request is too large.' });

  try {
    let payload;
    try {
      payload = JSON.parse(event.body);
    } catch (err) {
      return reply(400, { error: 'Invalid request.' });
    }
    // Hidden field only bots fill in: pretend it worked, save nothing.
    if (payload && payload.website) return reply(200, { ok: true, emailed: false });

    const checked = validate(payload, mail.todayET());
    if (checked.error) return reply(400, { error: checked.error });

    const out = await signUp(checked.guest);
    return reply(out.status, out.body);
  } catch (err) {
    console.error('visit-signup failed:', err.message);
    return reply(502, { error: FAILED });
  }
};
