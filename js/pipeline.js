// The admin recruiting pipeline: one column per stage, one card per person.
// A card is a row in `pipeline` pointing at a contact. The database moves
// cards forward by itself (see migration 029); this file shows them and lets
// an admin change a stage, note or follow-up date, or take someone out.

(function () {
  const STAGES = [
    ['new', 'New'], ['contacted', 'Contacted'], ['invited', 'Invited'], ['visited', 'Visited'],
    ['applied', 'Applied'], ['joined', 'Joined'], ['not_now', 'Not Now'],
  ];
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

  function cardHtml(p) {
    const c = p.contact;
    return `<div class="pipeline-card" data-id="${p.contact_id}">
      <strong>${esc(nameOf(c))}</strong>${c.dnc ? ' <span class="badge badge--dnc">DNC</span>' : ''}
      ${c.contact_name && c.business_name ? `<div>${esc(c.business_name)}</div>` : ''}
      ${c.industry ? `<div class="hint" style="margin:0;">${esc(c.industry)}</div>` : ''}
      <div><a href="tel:${esc(c.phone)}">${esc(c.phone)}</a></div>
      <label>Source<input type="text" data-field="source" list="pipeline-sources" placeholder="Where they came from" value="${esc(sourceOf(c))}"></label>
      <label>Follow up<input type="date" data-field="follow_up_date" value="${esc(c.follow_up_date || '')}"></label>
      <label>Note<textarea rows="2" data-field="note">${esc(p.note || '')}</textarea></label>
      <label>Stage<select data-field="stage">${STAGES.map(([v, l]) => `<option value="${v}" ${v === p.stage ? 'selected' : ''}>${l}</option>`).join('')}</select></label>
      <button type="button" class="btn btn--outline btn--sm" data-remove>Remove</button>
    </div>`;
  }

  function render() {
    if (!cards.length) {
      board().innerHTML = '<p class="empty-state">Nobody in the pipeline yet.</p>';
      return;
    }
    // Soonest follow-up first; people with no date after them, by name.
    const order = (a, b) => String(a.contact.follow_up_date || '9999').localeCompare(String(b.contact.follow_up_date || '9999'))
      || nameOf(a.contact).localeCompare(nameOf(b.contact));
    board().innerHTML = STAGES.map(([v, label]) => {
      const inStage = cards.filter((p) => p.stage === v).sort(order);
      return `<div class="pipeline-column" data-stage="${v}">
        <h3>${label} <span class="hint">${inStage.length}</span></h3>
        ${inStage.map(cardHtml).join('')}
      </div>`;
    }).join('');
  }

  async function change(el) {
    const id = el.closest('.pipeline-card').dataset.id;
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
    if (field === 'follow_up_date' || field === 'source') p.contact[field] = value;
    else p[field] = value;
    if (field === 'stage') render();
  }

  async function remove(button) {
    const id = button.closest('.pipeline-card').dataset.id;
    const p = cards.find((x) => x.contact_id === id);
    if (!p || !confirm(`Remove ${nameOf(p.contact)} from the pipeline? They stay in your contacts.`)) return;
    const { error } = await client.from('pipeline').delete().eq('contact_id', id);
    if (error) { showError(error.message); return; }
    cards = cards.filter((x) => x.contact_id !== id);
    render();
  }

  if (typeof document !== 'undefined') {
    document.addEventListener('change', (e) => {
      if (e.target.matches('.pipeline-card [data-field]')) change(e.target);
    });
    document.addEventListener('click', (e) => {
      if (e.target.matches('.pipeline-card [data-remove]')) remove(e.target);
    });
  }

  window.Pipeline = { load, STAGES };
})();
