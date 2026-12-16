// Backs the public holiday party RSVP page (party.html). No login. POST saves
// one RSVP (a second RSVP with the same email updates the first) and sends the
// guest a confirmation email, with a calendar button and file, blind-copying
// Derrick. A failed email never loses the RSVP: it is saved first.
//
// Like the profession vote, this is the only way the public page touches the
// database (service role; the table has no anonymous policies).

const { sb, sendViaRelay, esc, etToUtcMs, icsStamp, MEETING } = require('../lib/visit-mail');

const PARTY = {
  title: 'BNI Ignite Holiday Party',
  subtitle: 'White Elephant Gift Exchange',
  date: '2027-01-14',
  dateLabel: 'Thursday, January 14, 2027',
  startHour: 18,
  startMinute: 0,
  endHour: 20,
  endMinute: 0,
  timeLabel: '6:00 to 8:00 PM',
  place: 'Lucky Dill, Palm Harbor, FL',
};

const EMAIL_RE = /^[^\s@<>"',;]+@[^\s@<>"',;]+\.[^\s@<>"',;]{2,}$/;

function reply(statusCode, body) {
  return { statusCode, headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' }, body: JSON.stringify(body) };
}

const clean = (s) => String(s == null ? '' : s).replace(/\s+/g, ' ').trim();

// Returns { rsvp } ready to save, or { error }.
function validateRsvp(raw) {
  const p = raw || {};
  const name = clean(p.name);
  if (name.length < 2 || name.length > 80) return { error: 'Please enter your name.' };

  const email = clean(p.email).toLowerCase();
  if (email.length > 120 || !EMAIL_RE.test(email)) return { error: 'Please enter a valid email address.' };

  const phone = clean(p.phone);
  if (phone.length > 30) return { error: 'That phone number is too long.' };
  if (phone && phone.replace(/\D/g, '').length < 7) return { error: 'That phone number looks too short. Leave it blank or enter the full number.' };

  const guestsText = clean(p.guests);
  const guests = Number(guestsText);
  if (guestsText === '' || !Number.isInteger(guests) || guests < 1 || guests > 10) {
    return { error: 'Choose how many people will be coming, from 1 to 10 (including you).' };
  }

  const notes = String(p.notes == null ? '' : p.notes).replace(/\r/g, '').trim();
  if (notes.length > 300) return { error: 'Please keep your note under 300 characters.' };

  return { rsvp: { name, email, phone: phone || null, guests, notes: notes || null } };
}

// ---------- calendar ----------

function googleCalendarUrl() {
  const stamp = (h, m) => `20270114T${String(h).padStart(2, '0')}${String(m).padStart(2, '0')}00`;
  return 'https://calendar.google.com/calendar/render?action=TEMPLATE'
    + `&text=${encodeURIComponent(`${PARTY.title}: ${PARTY.subtitle}`)}`
    + `&dates=${stamp(PARTY.startHour, PARTY.startMinute)}/${stamp(PARTY.endHour, PARTY.endMinute)}`
    + `&ctz=${encodeURIComponent(MEETING.tz)}`
    + `&details=${encodeURIComponent('BNI Ignite holiday party with a white elephant gift exchange. Bring your family and friends!')}`
    + `&location=${encodeURIComponent(PARTY.place)}`;
}

function icsEscape(text) {
  return String(text).replace(/\\/g, '\\\\').replace(/;/g, '\\;').replace(/,/g, '\\,').replace(/\r?\n/g, '\\n');
}

function buildPartyIcs(nowMs) {
  const now = nowMs || Date.now();
  const start = etToUtcMs(PARTY.date, PARTY.startHour, PARTY.startMinute);
  const end = etToUtcMs(PARTY.date, PARTY.endHour, PARTY.endMinute);
  const lines = [
    'BEGIN:VCALENDAR',
    'VERSION:2.0',
    'PRODID:-//BNI Ignite//Holiday Party//EN',
    'CALSCALE:GREGORIAN',
    'METHOD:PUBLISH',
    'BEGIN:VEVENT',
    'UID:holiday-party-2027@bniignite',
    `DTSTAMP:${icsStamp(now)}`,
    `DTSTART:${icsStamp(start)}`,
    `DTEND:${icsStamp(end)}`,
    `SUMMARY:${icsEscape(`${PARTY.title}: ${PARTY.subtitle}`)}`,
    `LOCATION:${icsEscape(PARTY.place)}`,
    `DESCRIPTION:${icsEscape('BNI Ignite holiday party with a white elephant gift exchange. Bring your family and friends!')}`,
    'END:VEVENT',
    'END:VCALENDAR',
  ];
  return { filename: 'BNI-Ignite-Holiday-Party.ics', content: `${lines.join('\r\n')}\r\n` };
}

// ---------- confirmation email ----------

function buildConfirmation(rsvp, updated) {
  const first = rsvp.name.split(' ')[0];
  const people = rsvp.guests === 1 ? 'just you' : `${rsvp.guests} people, including you`;
  const subject = `You're on the list: BNI Ignite Holiday Party, January 14`;
  const rows = [
    ['When', `${PARTY.dateLabel}, ${PARTY.timeLabel}`],
    ['Where', PARTY.place],
    ['Coming', people],
    ['Food', 'Provided, plus one complimentary beverage ticket for each person'],
    ['Gift', 'Bring a white elephant gift, $30 or less'],
  ];
  const table = rows.map(([k, v]) => `<tr><td style="padding:9px 12px;font-size:14px;font-weight:bold;color:#7a1020;width:80px;vertical-align:top;border-bottom:1px solid #f0e4d4;">${esc(k)}</td><td style="padding:9px 12px;font-size:14px;color:#1a1d1a;border-bottom:1px solid #f0e4d4;">${esc(v)}</td></tr>`).join('');
  const html = `<!doctype html>
<html><body style="margin:0;padding:0;background:#f6f1e8;font-family:Arial,Helvetica,sans-serif;">
<span style="display:none;max-height:0;overflow:hidden;opacity:0;">${esc(`${PARTY.dateLabel}, ${PARTY.timeLabel}, ${PARTY.place}`)}</span>
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f6f1e8;padding:24px 0;"><tr><td align="center">
<table role="presentation" width="600" cellpadding="0" cellspacing="0" style="max-width:600px;width:100%;background:#ffffff;border-radius:10px;overflow:hidden;border:1px solid #e6dccb;">
<tr><td style="background:#a50f2b;padding:22px 28px;color:#ffffff;font-size:22px;font-weight:bold;">BNI Ignite Holiday Party</td></tr>
<tr><td style="background:#1f4d36;padding:9px 28px;color:#ffffff;font-size:14px;font-weight:bold;">White Elephant Gift Exchange</td></tr>
<tr><td style="padding:28px;">
<p style="margin:0 0 14px;font-size:15px;line-height:1.55;color:#1a1d1a;">Hi ${esc(first)},</p>
<p style="margin:0 0 14px;font-size:15px;line-height:1.55;color:#1a1d1a;">${updated ? 'We updated your RSVP.' : "You're on the list."} Here are the details:</p>
<table role="presentation" cellpadding="0" cellspacing="0" style="width:100%;margin:0 0 18px;border:1px solid #f0e4d4;border-radius:8px;">${table}</table>
<p style="margin:0 0 8px;"><a href="${esc(googleCalendarUrl())}" style="display:inline-block;background:#a50f2b;color:#ffffff;text-decoration:none;font-weight:bold;font-size:15px;padding:11px 20px;border-radius:6px;">Add to Google Calendar</a></p>
<p style="margin:0 0 16px;font-size:13px;line-height:1.5;color:#6b6258;">Use Apple Calendar or Outlook instead? Open the calendar file (.ics) attached to this email.</p>
<p style="margin:0 0 14px;font-size:15px;line-height:1.55;color:#1a1d1a;">Bring your family and friends! If your plans change, reply to this email or text ${esc(MEETING.textNumber)}.</p>
<p style="margin:0;font-size:15px;line-height:1.55;color:#1a1d1a;">See you there,<br>Derrick McKenzie<br>Growth Coordinator, BNI Ignite</p>
</td></tr>
</table></td></tr></table></body></html>`;
  const text = [
    `Hi ${first},`,
    '',
    `${updated ? 'We updated your RSVP.' : "You're on the list."} Here are the details:`,
    '',
    `When: ${PARTY.dateLabel}, ${PARTY.timeLabel}`,
    `Where: ${PARTY.place}`,
    `Coming: ${people}`,
    'Food: Provided, plus one complimentary beverage ticket for each person',
    'Gift: Bring a white elephant gift, $30 or less',
    '',
    `Add to Google Calendar: ${googleCalendarUrl()}`,
    '(Apple Calendar or Outlook: open the attached .ics file.)',
    '',
    `Bring your family and friends! If your plans change, reply to this email or text ${MEETING.textNumber}.`,
    '',
    'See you there,',
    'Derrick McKenzie',
    'Growth Coordinator, BNI Ignite',
  ].join('\n');
  return { subject, html, text, ics: buildPartyIcs() };
}

// ---------- handler ----------

exports.handler = async (event) => {
  const { SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY } = process.env;
  if (!SUPABASE_URL || !SUPABASE_SERVICE_ROLE_KEY) {
    return reply(500, { error: 'This page is not configured yet.' });
  }
  if (event.httpMethod !== 'POST') return reply(405, { error: 'Method not allowed.' });
  if ((event.body || '').length > 5000) return reply(413, { error: 'That request is too large.' });

  try {
    let payload;
    try {
      payload = JSON.parse(event.body);
    } catch (err) {
      return reply(400, { error: 'Invalid request.' });
    }

    // Hidden field only bots fill in: pretend it worked, save nothing.
    if (payload && payload.website) return reply(200, { ok: true, emailed: false });

    const checked = validateRsvp(payload);
    if (checked.error) return reply(400, { error: checked.error });
    const rsvp = checked.rsvp;

    const existing = await sb(`party_rsvps?email=eq.${encodeURIComponent(rsvp.email)}&select=id`);
    if (!existing.ok) return reply(502, { error: "Your RSVP couldn't be saved. Please try again in a moment." });
    const updated = Array.isArray(existing.body) && existing.body.length > 0;

    const saved = updated
      ? await sb(`party_rsvps?id=eq.${existing.body[0].id}`, {
        method: 'PATCH',
        headers: { Prefer: 'return=minimal' },
        body: JSON.stringify({ ...rsvp, updated_at: new Date().toISOString() }),
      })
      : await sb('party_rsvps', {
        method: 'POST',
        headers: { Prefer: 'return=minimal' },
        body: JSON.stringify(rsvp),
      });
    if (!saved.ok) return reply(502, { error: "Your RSVP couldn't be saved. Please try again in a moment." });

    const email = buildConfirmation(rsvp, updated);
    const sent = await sendViaRelay({
      to: rsvp.email,
      name: MEETING.fromName,
      replyTo: MEETING.replyTo,
      bcc: MEETING.bcc,
      subject: email.subject,
      html: email.html,
      text: email.text,
      ics: email.ics,
    });
    if (!sent.ok) console.error('party-rsvp confirmation email failed:', sent.error);

    return reply(200, { ok: true, updated, emailed: sent.ok, name: rsvp.name, guests: rsvp.guests });
  } catch (err) {
    console.error('party-rsvp failed:', err);
    return reply(500, { error: 'Something went wrong. Please try again.' });
  }
};

exports.validateRsvp = validateRsvp;
exports.buildConfirmation = buildConfirmation;
exports.googleCalendarUrl = googleCalendarUrl;
