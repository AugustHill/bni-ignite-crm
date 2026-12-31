// Puts the meeting date into the sign-up page, including the preview that shows
// when the link is texted or posted (those read the HTML without running scripts).

// Plain /visit points at this meeting until it has passed, then at the next Wednesday.
const FEATURED = '2027-01-13';

function pickDate(wanted, today) {
  const isWednesday = (iso) => new Date(iso + 'T12:00:00Z').getUTCDay() === 3;
  if (/^\d{4}-\d{2}-\d{2}$/.test(wanted || '') && !isNaN(new Date(wanted + 'T12:00:00Z')) && wanted > today && isWednesday(wanted)) return wanted;
  if (FEATURED > today) return FEATURED;
  const d = new Date(today + 'T12:00:00Z');
  do d.setUTCDate(d.getUTCDate() + 1); while (d.getUTCDay() !== 3);
  return d.toISOString().slice(0, 10);
}

export default async (request, context) => {
  const res = await context.next();
  if (!(res.headers.get('content-type') || '').includes('text/html')) return res;

  const today = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/New_York' }).format(new Date());
  const iso = pickDate(new URL(request.url).searchParams.get('date'), today);
  const day = new Date(iso + 'T12:00:00Z').toLocaleDateString('en-US', { weekday: 'long', month: 'long', day: 'numeric', timeZone: 'UTC' });

  const html = (await res.text())
    .replace('content="Visit BNI Ignite: reserve your seat"', `content="Visit BNI Ignite on ${day}"`)
    .replace('<title>Reserve your seat |', `<title>${day} |`)
    .replaceAll('Wednesdays, 7:30', `${day}, 7:30`)
    .replace('data-date=""', `data-date="${iso}"`);

  const headers = new Headers(res.headers);
  headers.delete('content-length');
  headers.delete('etag');
  headers.set('cache-control', 'no-cache');
  return new Response(html, { status: res.status, headers });
};

export const config = { path: ['/visit', '/visit.html'] };
