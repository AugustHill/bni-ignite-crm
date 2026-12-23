// The admin recruiting pipeline: a spreadsheet, one row per person.
// A row is a row in `pipeline` pointing at a contact. The database moves
// people forward by itself (see migration 029); this file shows them and lets
// an admin change a stage, note or follow-up date, or take someone out.

(function () {
  const STAGES = [
    ['new', 'New'], ['contacted', 'Contacted'], ['invited', 'Invited'], ['visited', 'Visited'],
    ['applied', 'Applied'], ['joined', 'Joined'], ['not_now', 'Not Now'],
  ];
  // The contact status that goes with each stage. New says nothing yet.
  const STATUS_FOR = {
    contacted: 'interested', invited: 'visit_scheduled', visited: 'visit_attended',
    applied: 'applied', joined: 'joined_bni', not_now: 'not_interested',
  };
  const esc = (s) => String(s == null ? '' : s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  let client = null;
  let cards = [];

  const board = () => document.getElementById('pipeline-board');
  const showError = (msg) => { document.getElementById('pipeline-error').textContent = msg || ''; };
  const nameOf = (c) => c.contact_name || c.business_name || '(no name)';
  // Contacts start out as 'manual', which only means nobody has said yet.
  const sourceOf = (c) => (c.source && c.source !== 'manual' ? c.source : '');

  async function load(supabaseClient) {
    client = supabaseClient;
    showError('');
    const { data, error } = await fetchAllRows(() => client.from('pipeline')
      .select('*, contact:contacts(id, business_name, contact_name, phone, industry, follow_up_date, dnc, source)')
      .order('contact_id'));
    if (error) {
      board().innerHTML = `<p class="empty-state">Couldn't load the pipeline: ${esc(error.message)}</p>`;
      return;
    }
    cards = (data || []).filter((p) => p.contact);
    render();
  }

  const COLUMNS = [
    ['name', 'Name'], ['business', 'Business'], ['industry', 'Industry'], ['phone', 'Phone'],
    ['source', 'Source'], ['stage', 'Stage'], ['follow', 'Follow up'], ['note', 'Note'],
  ];
  const stageIndex = (s) => STAGES.findIndex(([v]) => v === s);
  let filter = '';
  let sort = { key: 'stage', dir: 1 };

  function valueOf(p, key) {
    const c = p.contact;
    if (key === 'name') return nameOf(c);
    if (key === 'business') return c.business_name || '';
    if (key === 'industry') return c.industry || '';
    if (key === 'phone') return c.phone || '';
    if (key === 'source') return sourceOf(c);
    if (key === 'follow') return c.follow_up_date || '';
    if (key === 'note') return p.note || '';
    return String(stageIndex(p.stage));
  }

  // Blanks always sit at the bottom; ties go by follow-up date, then name.
  function compare(a, b) {
    const x = valueOf(a, sort.key);
    const y = valueOf(b, sort.key);
    if (!x !== !y) return x ? -1 : 1;
    return x.localeCompare(y) * sort.dir
      || String(a.contact.follow_up_date || '9999').localeCompare(String(b.contact.follow_up_date || '9999'))
      || nameOf(a.contact).localeCompare(nameOf(b.contact));
  }

  function rowHtml(p) {
    const c = p.contact;
    return `<tr data-id="${p.contact_id}">
      <td><strong>${esc(nameOf(c))}</strong>${c.dnc ? ' <span class="badge badge--dnc">DNC</span>' : ''}</td>
      <td>${esc(c.business_name || '')}</td>
      <td>${esc(c.industry || '')}</td>
      <td class="nowrap"><a href="tel:${esc(c.phone)}">${esc(c.phone)}</a></td>
      <td><input type="text" data-field="source" aria-label="Source" list="pipeline-sources" value="${esc(sourceOf(c))}"></td>
      <td><select data-field="stage" aria-label="Stage">${STAGES.map(([v, l]) => `<option value="${v}" ${v === p.stage ? 'selected' : ''}>${l}</option>`).join('')}</select></td>
      <td><input type="date" data-field="follow_up_date" aria-label="Follow up" value="${esc(c.follow_up_date || '')}"></td>
      <td><textarea rows="1" data-field="note" aria-label="Note">${esc(p.note || '')}</textarea></td>
      <td><button type="button" class="btn btn--outline btn--sm" data-remove>Remove</button></td>
    </tr>`;
  }

  function render() {
    const count = (v) => cards.filter((p) => p.stage === v).length;
    document.getElementById('pipeline-stage-filter').innerHTML = `<option value="">All stages (${cards.length})</option>`
      + STAGES.map(([v, l]) => `<option value="${v}" ${v === filter ? 'selected' : ''}>${l} (${count(v)})</option>`).join('');
    if (!cards.length) {
      board().innerHTML = '<p class="empty-state">Nobody in the pipeline yet.</p>';
      return;
    }
    const rows = cards.filter((p) => !filter || p.stage === filter).sort(compare);
    const arrow = (key) => (key === sort.key ? (sort.dir === 1 ? 'sort-asc' : 'sort-desc') : '');
    board().innerHTML = rows.length ? `<table class="pipeline-table">
      <thead><tr>${COLUMNS.map(([k, l]) => `<th data-sort="${k}" class="${arrow(k)}">${l}</th>`).join('')}<th></th></tr></thead>
      <tbody>${rows.map(rowHtml).join('')}</tbody>
    </table>` : '<p class="empty-state">Nobody in that stage.</p>';
  }

  async function change(el) {
    const id = el.closest('tr').dataset.id;
    const p = cards.find((x) => x.contact_id === id);
    if (!p) return;
    const field = el.dataset.field;
    const value = el.value.trim() || null;
    showError('');
    let result;
    if (field === 'follow_up_date') result = await client.from('contacts').update({ follow_up_date: value }).eq('id', id);
    else if (field === 'source') result = await client.from('contacts').update({ source: value || 'manual' }).eq('id', id);
    else if (field === 'stage') result = await client.from('pipeline').update({ stage: value, stage_changed_at: new Date().toISOString() }).eq('contact_id', id);
    else result = await client.from('pipeline').update({ note: value }).eq('contact_id', id);
    if (result.error) { showError(`That change didn't save: ${result.error.message}`); render(); return; }
    if (field === 'stage' && STATUS_FOR[value]) {
      const { error } = await client.from('contacts').update({ status: STATUS_FOR[value] }).eq('id', id);
      if (error) showError(`The stage saved, but their contact status didn't: ${error.message}`);
    }
    if (field === 'follow_up_date' || field === 'source') p.contact[field] = value;
    else p[field] = value;
    if (field === 'stage') render();
  }

  async function remove(button) {
    const id = button.closest('tr').dataset.id;
    const p = cards.find((x) => x.contact_id === id);
    if (!p || !confirm(`Remove ${nameOf(p.contact)} from the pipeline? They stay in your contacts.`)) return;
    const { error } = await client.from('pipeline').delete().eq('contact_id', id);
    if (error) { showError(error.message); return; }
    cards = cards.filter((x) => x.contact_id !== id);
    render();
  }

  if (typeof document !== 'undefined') {
    document.addEventListener('change', (e) => {
      if (e.target.matches('.pipeline-table [data-field]')) change(e.target);
      if (e.target.id === 'pipeline-stage-filter') { filter = e.target.value; render(); }
    });
    document.addEventListener('click', (e) => {
      if (e.target.matches('.pipeline-table [data-remove]')) remove(e.target);
      if (e.target.matches('.pipeline-table th[data-sort]')) {
        const key = e.target.dataset.sort;
        sort = { key, dir: sort.key === key ? -sort.dir : 1 };
        render();
      }
    });
  }

  window.Pipeline = { load, STAGES, STATUS_FOR };
})();
