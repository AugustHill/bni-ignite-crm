// BNI Ignite mail relay. Paste this into a Google Apps Script project created
// while signed in as the BNI Ignite Gmail account, then deploy it as a web app
// ("Execute as: Me", "Who has access: Anyone"). The CRM's Netlify functions
// POST each visitor email here, and Gmail sends it from that account.
//
// Setup (full steps in the repo README, "Visitor emails"):
//   1. Project Settings -> Script properties -> add RELAY_SECRET = a long
//      random string. The same value goes in Netlify as MAIL_RELAY_SECRET.
//   2. Deploy -> New deployment -> Web app. Copy the /exec URL, it goes in
//      Netlify as MAIL_RELAY_URL.
//
// Anything that doesn't carry the right secret is refused, so knowing the
// web app's URL isn't enough to send mail through it.

function doPost(e) {
  try {
    var body = JSON.parse(e.postData.contents);
    var secret = PropertiesService.getScriptProperties().getProperty('RELAY_SECRET');
    if (!secret || body.secret !== secret) {
      return reply_({ ok: false, error: 'unauthorized' });
    }
    // Calendar invitations are their own request (no email in it): the CRM
    // asks for the invite first, then sends the email that mentions it.
    if (body.calendar) {
      return reply_(handleCalendar_(body.calendar));
    }
    if (!body.to || !body.subject) {
      return reply_({ ok: false, error: 'missing to or subject' });
    }

    var options = {
      name: body.name || 'BNI Ignite',
      htmlBody: body.html || ''
    };
    if (body.bcc) options.bcc = body.bcc;
    if (body.replyTo) options.replyTo = body.replyTo;
    if (body.ics && body.ics.content) {
      options.attachments = [
        Utilities.newBlob(body.ics.content, 'text/calendar', body.ics.filename || 'invite.ics')
      ];
    }

    MailApp.sendEmail(body.to, body.subject, body.text || '', options);
    return reply_({ ok: true });
  } catch (err) {
    return reply_({ ok: false, error: String(err) });
  }
}

// Puts the meeting on the visitor's own Google Calendar by inviting them to an
// event on the BNI Ignite account's calendar (Google sends the invitation and
// shows Yes / No buttons). c = { action: 'invite' | 'cancel', guest, title,
// start, end (ISO times), location, description, removeStart, removeEnd }.
// 'removeStart/removeEnd' name an earlier copy of the meeting to delete first
// (a moved date). Safe to repeat: an invite that already exists isn't doubled.
function handleCalendar_(c) {
  var guest = String(c.guest || '').trim().toLowerCase();
  if (!guest) return { ok: false, error: 'missing guest' };
  var cal = CalendarApp.getDefaultCalendar();
  var removed = 0;
  if (c.removeStart && c.removeEnd) {
    removed += removeEvents_(cal, new Date(c.removeStart), new Date(c.removeEnd), c.title, guest);
  }
  var start = new Date(c.start);
  var end = new Date(c.end);
  if (isNaN(start.getTime()) || isNaN(end.getTime())) return { ok: false, error: 'bad start or end' };
  if (c.action === 'cancel') {
    removed += removeEvents_(cal, start, end, c.title, guest);
    return { ok: true, removed: removed };
  }
  if (findEvents_(cal, start, end, c.title, guest).length) {
    return { ok: true, existing: true };
  }
  var event = cal.createEvent(c.title, start, end, {
    location: c.location || '',
    description: c.description || '',
    guests: guest,
    sendInvites: true
  });
  event.setGuestsCanInviteOthers(false);
  event.setGuestsCanModify(false);
  event.setGuestsCanSeeGuests(false);
  return { ok: true, created: true, removed: removed };
}

function findEvents_(cal, start, end, title, guest) {
  var pad = 60 * 60 * 1000;
  return cal.getEvents(new Date(start.getTime() - pad), new Date(end.getTime() + pad)).filter(function (ev) {
    if (ev.getTitle() !== title) return false;
    return ev.getGuestList().some(function (g) {
      return String(g.getEmail()).toLowerCase() === guest;
    });
  });
}

function removeEvents_(cal, start, end, title, guest) {
  var found = findEvents_(cal, start, end, title, guest);
  found.forEach(function (ev) { ev.deleteEvent(); });
  return found.length;
}

function reply_(obj) {
  return ContentService
    .createTextOutput(JSON.stringify(obj))
    .setMimeType(ContentService.MimeType.JSON);
}

// Run once by hand from the editor to grant the Calendar permission, before
// deploying a new version.
function authorizeCalendar() {
  CalendarApp.getDefaultCalendar().getName();
}
