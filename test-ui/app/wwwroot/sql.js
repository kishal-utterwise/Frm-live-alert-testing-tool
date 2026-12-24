// SQL query tab: runs one statement on the local FRM_DB and keeps named queries in saved-queries.json.
let sqlSaved = [];

function showTab(name) {
  $('testerTab').classList.toggle('hidden', name !== 'tester');
  $('sqlTab').classList.toggle('hidden', name !== 'sql');
  $('tabTesterBtn').classList.toggle('active', name === 'tester');
  $('tabSqlBtn').classList.toggle('active', name === 'sql');
  localStorage.setItem('frmTestUiTab', name);
  if (name === 'sql') loadSavedQueries();
}

async function loadSavedQueries() {
  try {
    sqlSaved = await api('/api/sql/saved');
    renderSavedQueries();
  } catch (e) {
    showError('Could not load saved queries: ' + e.message);
  }
}

function renderSavedQueries() {
  const filter = $('sqlFilter').value.trim().toLowerCase();
  const current = $('sqlName').value.trim().toLowerCase();
  const list = sqlSaved.filter(q => !filter || q.Name.toLowerCase().includes(filter));
  $('sqlSavedList').innerHTML = list.length
    ? list.map(q => `<li data-name="${esc(q.Name)}" class="${q.Name.toLowerCase() === current ? 'active' : ''}" title="${esc(q.Sql)}">
        <span>${esc(q.Name)}</span><button class="small danger" data-delete="${esc(q.Name)}" title="Delete">×</button></li>`).join('')
    : `<li class="muted">${sqlSaved.length ? 'No match' : 'No saved queries yet'}</li>`;
}

function openSavedQuery(name) {
  const q = sqlSaved.find(x => x.Name === name);
  if (!q) return;
  $('sqlName').value = q.Name;
  $('sqlText').value = q.Sql;
  renderSavedQueries();
}

async function saveQuery() {
  const name = $('sqlName').value.trim();
  const sql = $('sqlText').value.trim();
  if (!name) { showError('Give the query a name before saving.'); $('sqlName').focus(); return; }
  if (!sql) { showError('There is no SQL to save.'); return; }
  const exists = sqlSaved.some(q => q.Name.toLowerCase() === name.toLowerCase());
  if (exists && !confirm(`A query named "${name}" already exists. Replace it?`)) return;
  showError(null);
  try {
    await api('/api/sql/saved', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ Name: name, Sql: sql }) });
    flash(exists ? `Query "${name}" updated` : `Query "${name}" saved`);
    await loadSavedQueries();
  } catch (e) {
    showError('Save failed: ' + e.message);
  }
}

async function deleteSavedQuery(name) {
  if (!confirm(`Delete saved query "${name}"?`)) return;
  try {
    await api(`/api/sql/saved/${encodeURIComponent(name)}`, { method: 'DELETE' });
    flash(`Query "${name}" deleted`);
    await loadSavedQueries();
  } catch (e) {
    showError('Delete failed: ' + e.message);
  }
}

// Runs the selected text when there is a selection, otherwise the whole editor.
async function runQuery() {
  const box = $('sqlText');
  const selected = box.value.substring(box.selectionStart, box.selectionEnd).trim();
  const sql = selected || box.value.trim();
  if (!sql) return;
  const allowChanges = $('sqlAllowChanges').checked;
  if (allowChanges && !/^\s*(select|with)\b/i.test(sql.replace(/^(\s+|--[^\n]*\n|\/\*[\s\S]*?\*\/)+/, '')) &&
      !confirm('This statement can change FRM_DB and is committed at once. Run it?')) return;
  showError(null);
  $('sqlRunBtn').disabled = true;
  $('sqlStatus').innerHTML = '<span class="spinner"></span>Running…';
  $('sqlResult').innerHTML = '';
  try {
    const r = await api('/api/sql/run', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ Sql: sql, AllowChanges: allowChanges }) });
    const skippedNote = r.skipped?.length
      ? `<div class="muted">Skipped SQL*Plus line(s), not sent to Oracle: ${r.skipped.map(l => `<code>${esc(l)}</code>`).join(', ')}</div>` : '';
    if (r.kind === 'change') {
      const affected = r.rowsAffected >= 0 ? `${r.rowsAffected} row(s) affected` : 'block ran';
      $('sqlStatus').innerHTML = `<span class="sql-ok">✓ Done: ${affected}, committed (${r.seconds}s)</span>${skippedNote}`;
      $('sqlResult').innerHTML = r.output?.length
        ? `<div class="sql-output-head">DBMS_OUTPUT <button class="small" id="sqlCopyOutput">Copy</button></div><pre class="sql-output">${esc(r.output.join('\n'))}</pre>`
        : '';
      if (r.output?.length) $('sqlCopyOutput').onclick = () => navigator.clipboard.writeText(r.output.join('\n')).then(() => flash('DBMS_OUTPUT copied'));
      return;
    }
    $('sqlStatus').innerHTML = `${r.rows.length} row(s)${r.truncated ? ` — only the first ${r.maxRows} shown` : ''} in ${r.seconds}s${skippedNote}`;
    $('sqlResult').innerHTML = r.rows.length || r.columns.length
      ? `<table><thead><tr><th>#</th>${r.columns.map(c => `<th>${esc(c)}</th>`).join('')}</tr></thead><tbody>${
          r.rows.map((row, i) => `<tr><td class="rn">${i + 1}</td>${row.map(v => v === null
            ? '<td class="null">null</td>'
            : `<td title="${esc(v)}">${esc(v)}</td>`).join('')}</tr>`).join('')}</tbody></table>`
      : '';
  } catch (e) {
    $('sqlStatus').textContent = '';
    showError(e.message);
  } finally {
    $('sqlRunBtn').disabled = false;
  }
}

$('tabTesterBtn').onclick = () => showTab('tester');
$('tabSqlBtn').onclick = () => showTab('sql');
$('sqlRunBtn').onclick = runQuery;
$('sqlSaveBtn').onclick = saveQuery;
$('sqlNewBtn').onclick = () => { $('sqlName').value = ''; $('sqlText').value = ''; $('sqlResult').innerHTML = ''; $('sqlStatus').textContent = ''; renderSavedQueries(); $('sqlText').focus(); };
$('sqlFilter').oninput = renderSavedQueries;
$('sqlSavedList').onclick = e => {
  const del = e.target.closest('[data-delete]');
  if (del) { e.stopPropagation(); deleteSavedQuery(del.dataset.delete); return; }
  const li = e.target.closest('li[data-name]');
  if (li) openSavedQuery(li.dataset.name);
};
$('sqlText').addEventListener('keydown', e => {
  if (e.key === 'Enter' && (e.ctrlKey || e.metaKey)) { e.preventDefault(); runQuery(); }
  if (e.key === 'Tab') { e.preventDefault(); document.execCommand('insertText', false, '    '); }
});
if (localStorage.getItem('frmTestUiTab') === 'sql') showTab('sql');
