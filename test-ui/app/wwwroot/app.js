'use strict';

// ---------- fixed data ----------

const ENUMS = {
  type: { 0: 'Credit', 1: 'Debit' },
  category: { 0: 'Withdrawal', 1: 'Deposit', 4: 'Transfer' },
  channel: { 0: 'Branch', 1: 'ATM', 2: 'BranchATM', 4: 'EChannel', 8: 'OtherBankATM' },
  mode: { 0: 'Cash', 4: 'Neft', 5: 'Rtgs', 6: 'Imps', 7: 'Upi', 9: 'Digital', 15: 'Transfer' },
};
const ALL_MODES = ['Cash', 'Cheque', 'DemandDraft', 'PayOrder', 'Neft', 'Rtgs', 'Imps', 'Upi', 'Card', 'Digital', 'FixedDeposit', 'GSec', 'CallMoney', 'Tbill', 'Other', 'Transfer'];
const ALL_CHANNELS = ['Branch', 'ATM', 'BranchATM', 'Clearing', 'EChannel', 'SystemGenerated', 'POS', 'POSEcommerce', 'OtherBankATM', 'AcquirerATM'];
const ALL_CATEGORIES = ['Withdrawal', 'Deposit', 'InwardClearing', 'OutwardClearing', 'Transfer', 'Interest'];

// Same classification as FRM Common.cs: digital = NEFT/RTGS/IMPS/UPI/Digital mode or EChannel; ATM = ATM/BranchATM/OtherBankATM.
const isCash = t => t.mode === 0;
const isDigital = t => [4, 5, 6, 7, 9].includes(t.mode) || t.channel === 4;
const isAtm = t => [1, 2, 8].includes(t.channel);

// One entry per rule family. "starts" = the credit that opens the watch, "counts" = the transaction the rule checks.
const FAMILIES = {
  moneyPassesStraightThrough: {
    code: 'A1.1', title: 'Money passes straight through',
    slot: 'lastLargeCredit', sum: 'debitedSinceLargeCredit', creditWord: 'large credit', outWord: 'debited',
    isStart: t => t.type === 0, isCounted: t => t.type === 1, countedWord: 'a debit',
    actions: [
      { key: 'start', label: 'Large credit (starts the watch)', type: 0, category: 1, mode: 4, channel: 4 },
      { key: 'count', label: 'Debit (money going out)', type: 1, category: 4, mode: 15, channel: 0 },
    ],
  },
  cashInDigitalOut: {
    code: 'A1.4', title: 'Cash in, digital out',
    slot: 'lastBigCashCredit', sum: 'digitalDebitedSinceCashCredit', creditWord: 'cash credit', outWord: 'sent out digitally',
    isStart: t => t.type === 0 && isCash(t), isCounted: t => t.type === 1 && isDigital(t), countedWord: 'a digital debit (NEFT/RTGS/IMPS/UPI/Digital or EChannel)',
    actions: [
      { key: 'start', label: 'Cash credit (starts the watch)', type: 0, category: 1, mode: 0, channel: 0 },
      { key: 'count', label: 'Digital debit, UPI (money going out)', type: 1, category: 4, mode: 7, channel: 4 },
    ],
  },
  digitalCreditAtmCashOut: {
    code: 'A1.5', title: 'Digital credit, ATM cash-out',
    slot: 'lastBigDigitalCredit', sum: 'atmDebitedSinceDigitalCredit', creditWord: 'digital credit', outWord: 'withdrawn at ATMs',
    isStart: t => t.type === 0 && isDigital(t), isCounted: t => t.type === 1 && isAtm(t), countedWord: 'an ATM debit (channel ATM/BranchATM/OtherBankATM)',
    actions: [
      { key: 'start', label: 'Digital credit, NEFT (starts the watch)', type: 0, category: 1, mode: 4, channel: 4 },
      { key: 'count', label: 'ATM withdrawal (money going out)', type: 1, category: 0, mode: 0, channel: 1 },
    ],
  },
  splittingCashDeposits: {
    code: 'A1.7', title: 'Splitting cash deposits',
    actions: [
      { key: 'small', label: 'Small cash deposit (below X, counted)', type: 0, category: 1, mode: 0, channel: 0 },
      { key: 'big', label: 'Big cash deposit (X or more, resets the count)', type: 0, category: 1, mode: 0, channel: 0 },
    ],
  },
};

const SUMMARY_GROUPS = [
  ['A1.1', ['lastLargeCreditAmount', 'lastLargeCreditAt', 'lastLargeCreditTxnId', 'debitedSinceLargeCredit']],
  ['A1.4', ['lastBigCashCreditAmount', 'lastBigCashCreditAt', 'lastBigCashCreditTxnId', 'digitalDebitedSinceCashCredit']],
  ['A1.5', ['lastBigDigitalCreditAmount', 'lastBigDigitalCreditAt', 'lastBigDigitalCreditTxnId', 'atmDebitedSinceDigitalCredit']],
  ['A1.7', ['smallCashDepositStartAt', 'smallCashDepositFirstTxnId', 'smallCashDepositFirstAmount', 'smallCashDepositCount', 'smallCashDepositSum']],
];

const state = { accounts: [], rules: [], a1Rules: [], summary: null, history: [], lastRequest: null, shownIndex: -1 };

// ---------- small helpers ----------

const $ = id => document.getElementById(id);
const esc = v => String(v ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const rs = v => (v === null || v === undefined || v === '' || isNaN(Number(v))) ? esc(v ?? '') : '₹' + Number(v).toLocaleString('en-IN', { maximumFractionDigits: 2 });
const num = v => (v === null || v === undefined || v === '' || isNaN(Number(v))) ? esc(v ?? '') : Number(v).toLocaleString('en-IN', { maximumFractionDigits: 2 });
const pad = n => String(n).padStart(2, '0');
const nowLocal = () => { const d = new Date(); return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`; };
const when = v => v ? new Date(v).toLocaleString('en-IN', { day: '2-digit', month: 'short', hour: '2-digit', minute: '2-digit', second: '2-digit' }) : '';
const enumName = (list, v) => v === null || v === undefined ? '' : (list[v] ?? v);
const familyOf = fn => Object.keys(FAMILIES).find(f => (fn || '').startsWith(f));
const intOrNull = v => v === '' || v === null || v === undefined ? null : parseInt(v, 10);

async function api(path, options) {
  const res = await fetch(path, options);
  const text = await res.text();
  let body;
  try { body = text ? JSON.parse(text) : null; } catch { body = { error: text }; }
  if (!res.ok) throw new Error(body?.error || `HTTP ${res.status}`);
  return body;
}

function showError(msg) {
  const box = $('globalError');
  box.textContent = msg || '';
  box.classList.toggle('hidden', !msg);
}

function fillSelect(id, map) {
  $(id).innerHTML = Object.entries(map).map(([v, n]) => `<option value="${v}">${n}</option>`).join('');
}

// ---------- 1. account + customer ----------

function renderAccounts(selectId) {
  $('account').innerHTML = state.accounts.map(a => `<option value="${a.id}">${esc(a.accountNumber)} (id ${a.id}, branch ${esc(a.branch_Id)})</option>`).join('');
  const wanted = selectId ?? localStorage.getItem('frmTest.account');
  if (wanted && state.accounts.some(a => String(a.id) === String(wanted))) $('account').value = wanted;
  onAccountChange();
}

function onAccountChange() {
  const acc = state.accounts.find(a => String(a.id) === $('account').value);
  $('branchId').value = acc?.branch_Id ?? '';
  const customers = acc?.customers || [];
  $('customer').innerHTML = customers.length
    ? customers.map(c => `<option value="${c.id}">${esc(c.ucic || 'customer')} (id ${c.id}${c.relation ? ', ' + esc(c.relation.toLowerCase()) : ''})</option>`).join('')
    : '<option value="">no customer linked</option>';
  localStorage.setItem('frmTest.account', $('account').value);
  refreshState();
}

async function loadAccounts(selectId) {
  state.accounts = await api('/api/accounts');
  renderAccounts(selectId);
}

async function produce() {
  const acc = state.accounts.find(a => String(a.id) === $('account').value);
  const branchId = acc?.branch_Id ?? 201;
  if (!confirm(`Create a new test customer and account in FRM_DB (branch ${branchId})?`)) return;
  showError(null);
  $('produceBtn').disabled = true;
  try {
    const r = await api('/api/produce', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ BranchId: branchId }) });
    await loadAccounts(r.accountId);
    flash(`Created account ${r.accountNumber} (id ${r.accountId}) with customer ${r.ucic} (id ${r.customerId}).`);
  } catch (e) {
    showError('Create failed: ' + e.message);
  } finally {
    $('produceBtn').disabled = false;
  }
}

function flash(text, bad = false) {
  const el = document.createElement('div');
  el.className = bad ? 'flash flash-bad' : 'flash';
  el.textContent = text;
  document.body.appendChild(el);
  setTimeout(() => el.remove(), 4000);
}

// ---------- 2. rule + transaction ----------

function currentRule() { return state.a1Rules.find(r => `${r.id}|${r.leafIndex}` === $('rule').value); }
function currentAction() { const r = currentRule(); return r ? FAMILIES[r.family].actions.find(a => a.key === $('action').value) : null; }

function renderRuleOptions() {
  state.a1Rules = [];
  for (const r of state.rules)
    r.leaves.forEach((leaf, i) => {
      const family = familyOf(leaf.function);
      if (family) state.a1Rules.push({ ...r, leaf, leafIndex: i, family });
    });
  if (!state.a1Rules.length) {
    $('rule').innerHTML = '<option value="">no active A1.1/A1.4/A1.5/A1.7 rule</option>';
    $('action').innerHTML = '';
    $('ruleText').innerHTML = '<span class="warn">No active A1.1 / A1.4 / A1.5 / A1.7 rule in FRM_DB.</span>';
    return;
  }
  const previous = $('rule').value;
  $('rule').innerHTML = state.a1Rules.map(r =>
    `<option value="${r.id}|${r.leafIndex}">${FAMILIES[r.family].code} ${FAMILIES[r.family].title} (rule #${r.id} ${esc(r.code)})</option>`).join('');
  if (state.a1Rules.some(r => `${r.id}|${r.leafIndex}` === previous)) $('rule').value = previous;
  onRuleChange();
}

function windowOf(p) {
  for (const unit of ['Days', 'Months', 'Hours', 'Minutes'])
    if (p['LastN' + unit] !== undefined) return { n: parseInt(p['LastN' + unit], 10) || 0, unit };
  return { n: 0, unit: 'Days' };
}

function ruleSentence(r) {
  const p = r.leaf.parameters || {};
  const w = windowOf(p);
  const win = `${w.n} ${w.unit.toLowerCase()}`;
  const f = FAMILIES[r.family];
  if (r.family === 'splittingCashDeposits')
    return `Alert when there are at least <b>${num(p.MinDepositCount)}</b> cash deposits, each below <b>${rs(p.ThresholdAmount)}</b>, adding up to at least <b>${rs(p.MinDepositTotal)}</b>, within <b>${win}</b> of the first one.`;
  return `Alert when a ${f.creditWord} of at least <b>${rs(p.ThresholdAmount)}</b> comes in and <b>${num(p.DebitPercent)}%</b> or more of it is ${f.outWord} within <b>${win}</b>. Every further debit after that alerts again.`;
}

function onRuleChange() {
  const r = currentRule();
  if (!r) return;
  const f = FAMILIES[r.family];
  const prevKey = $('action').value;
  $('action').innerHTML = f.actions.map(a => `<option value="${a.key}">${esc(a.label)}</option>`).join('');
  if (f.actions.some(a => a.key === prevKey)) $('action').value = prevKey;
  const warn = r.notLiveUntil ? `<div class="warn">This rule is not live until ${esc(r.notLiveUntil)}.</div>` : '';
  const sev = r.severity ? ` <span class="muted">Severity ${esc(r.severity)} → decision ${r.severity === 'HIGH' ? 'HOLD' : ['VERY_HIGH', 'EXTREMELY_HIGH'].includes(r.severity) ? 'BLOCK' : 'ALLOW'} when it matches.</span>` : '';
  $('ruleText').innerHTML = ruleSentence(r) + sev + warn;
  onActionChange();
}

function onActionChange() {
  const a = currentAction();
  if (!a) return;
  $('type').value = a.type; $('category').value = a.category; $('mode').value = a.mode; $('channel').value = a.channel;
  $('amount').value = suggestAmount();
  updateHint();
}

function formTxn() {
  return {
    type: parseInt($('type').value, 10), mode: parseInt($('mode').value, 10), channel: parseInt($('channel').value, 10),
    amount: Number($('amount').value || 0), at: new Date($('dateTime').value || nowLocal()),
  };
}

function addPeriod(start, n, unit) {
  const d = new Date(start);
  if (unit === 'Days') d.setDate(d.getDate() + n);
  else if (unit === 'Months') d.setMonth(d.getMonth() + n);
  else if (unit === 'Hours') d.setHours(d.getHours() + n);
  else d.setMinutes(d.getMinutes() + n);
  return d;
}

// Slot of a family from the current summary row, if it is still inside the rule window at time "at".
function openSlot(family, p, at) {
  const f = FAMILIES[family];
  const s = state.summary;
  const w = windowOf(p);
  if (family === 'splittingCashDeposits') {
    if (!s || s.smallCashDepositFirstTxnId == null || !s.smallCashDepositStartAt) return null;
    const end = addPeriod(s.smallCashDepositStartAt, w.n, w.unit);
    return at >= new Date(s.smallCashDepositStartAt) && at <= end ? { count: s.smallCashDepositCount || 0, sum: Number(s.smallCashDepositSum || 0), start: s.smallCashDepositStartAt, end } : null;
  }
  if (!s || s[f.slot + 'TxnId'] == null || s[f.slot + 'Amount'] == null) return null;
  const credit = Number(s[f.slot + 'Amount']);
  if (credit < Number(p.ThresholdAmount || 0)) return null;
  const end = addPeriod(s[f.slot + 'At'], w.n, w.unit);
  if (!(at >= new Date(s[f.slot + 'At']) && at <= end)) return null;
  return { credit, out: Number(s[f.sum] || 0), at: s[f.slot + 'At'], txnId: s[f.slot + 'TxnId'], end };
}

function suggestAmount() {
  const r = currentRule(), a = currentAction();
  if (!r || !a) return '';
  const p = r.leaf.parameters || {};
  const X = Number(p.ThresholdAmount || 0);
  if (r.family === 'splittingCashDeposits') return a.key === 'big' ? X : Math.max(1, Math.round(X * 0.8));
  if (a.key === 'start') return Math.round(X * 1.2);
  const slot = openSlot(r.family, p, new Date($('dateTime').value || nowLocal()));
  if (!slot) return Math.round(X * 0.3);
  const needed = Math.ceil(slot.credit * Number(p.DebitPercent || 0) / 100 - slot.out);
  return needed > 0 ? needed : Math.round(slot.credit * 0.05) || 1;
}

function updateHint() {
  const r = currentRule(), a = currentAction();
  if (!r || !a) { $('hint').innerHTML = ''; return; }
  const p = r.leaf.parameters || {};
  const X = Number(p.ThresholdAmount || 0);
  const t = formTxn();
  const lines = [];
  const bad = msg => lines.push(`<div class="hint-bad">✗ ${msg}</div>`);
  const good = msg => lines.push(`<div class="hint-good">✓ ${msg}</div>`);
  const info = msg => lines.push(`<div>${msg}</div>`);

  if (!(t.amount > 0)) bad('Enter an amount above 0.');

  if (r.family === 'splittingCashDeposits') {
    const K = Number(p.MinDepositCount || 0), Y = Number(p.MinDepositTotal || 0);
    if (!(t.type === 0 && isCash(t))) bad('Not a cash credit: A1.7 ignores it.');
    else if (t.amount >= X) info(`Cash deposit of ${rs(X)} or more: no alert, and it <b>resets</b> the small-deposit count.`);
    else {
      const slot = openSlot(r.family, p, t.at);
      const count = (slot?.count || 0) + 1, total = (slot?.sum || 0) + t.amount;
      info(slot ? `Open window since ${when(slot.start)} (ends ${when(slot.end)}): ${slot.count} deposit(s), ${rs(slot.sum)}.` : 'No open window: this deposit starts a new one.');
      const meets = count >= K && total >= Y;
      (meets ? good : bad)(`With this one: <b>${count}</b> deposit(s) (need ${K}), total <b>${rs(total)}</b> (need ${rs(Y)}) → ${meets ? 'ALERT expected' : 'no alert yet'}.`);
    }
  } else {
    const f = FAMILIES[r.family];
    if (a.key === 'start') {
      if (!f.isStart(t)) bad(`With this mode/channel it is not a ${f.creditWord}, so it does not start the watch.`);
      else if (t.amount < X) bad(`Below ${rs(X)}: not a ${f.creditWord} for this rule, nothing starts.`);
      else good(`${f.creditWord[0].toUpperCase() + f.creditWord.slice(1)} of ${rs(t.amount)} ≥ ${rs(X)}: starts (or restarts) the watch, ${f.outWord} total goes back to 0. No alert on the credit itself.`);
    } else {
      if (!f.isCounted(t)) bad(`With this mode/channel it is not ${f.countedWord}, so ${f.code} does not run.`);
      const slot = openSlot(r.family, p, t.at);
      if (!slot) bad(`No ${f.creditWord} of ${rs(X)} or more inside the window yet. Send one first ("${f.actions[0].label}").`);
      else {
        const P = Number(p.DebitPercent || 0);
        const total = slot.out + t.amount;
        const pct = Math.round(total * 10000 / slot.credit) / 100;
        const needed = Math.max(0, Math.ceil(slot.credit * P / 100 - slot.out));
        info(`${f.creditWord[0].toUpperCase() + f.creditWord.slice(1)} ${rs(slot.credit)} on ${when(slot.at)} (txn ${slot.txnId}), already ${f.outWord}: ${rs(slot.out)}. Watch ends ${when(slot.end)}.`);
        info(`To reach ${P}% the amount must be at least <b>${rs(needed)}</b>.`);
        if (f.isCounted(t)) (pct >= P ? good : bad)(`With this one: ${rs(total)} of ${rs(slot.credit)} = <b>${pct}%</b> → ${pct >= P ? 'ALERT expected' : 'no alert'}.`);
      }
    }
  }
  if (!$('updateSummary').checked) info('<span class="warn">Summary update is OFF: the next transaction will not see this one.</span>');
  $('hint').innerHTML = lines.join('');
}

function buildRequest() {
  const dt = $('dateTime').value || nowLocal();
  const at = dt.length === 16 ? dt + ':00' : dt;
  return {
    transactionId: intOrNull($('txnId').value),
    account_Id: intOrNull($('account').value),
    customer_Id: intOrNull($('customer').value),
    branch_Id: intOrNull($('branchId').value),
    type: parseInt($('type').value, 10),
    category: parseInt($('category').value, 10),
    channel: parseInt($('channel').value, 10),
    modeOfTransaction: parseInt($('mode').value, 10),
    amount: $('amount').value === '' ? null : Number($('amount').value),
    transactionDateTime: at,
    valueDateTime: at,
    narration: $('narration').value || null,
  };
}

// ---------- send / resend / reset ----------

async function send(request, updateSummary, isResend) {
  showError(null);
  const buttons = ['sendBtn', 'resendBtn', 'resetBtn'].map($);
  buttons.forEach(b => b.disabled = true);
  try {
    localStorage.setItem('frmTest.url', $('frmUrl').value.trim());
    const result = await api('/api/send', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ Transaction: request, FrmBaseUrl: $('frmUrl').value.trim(), UpdateSummary: updateSummary, IsResend: isResend }),
    });
    result.request = request;
    result.sentAt = new Date().toLocaleTimeString();
    result.ruleLabel = isResend ? state.lastLabel : `${currentRule() ? FAMILIES[currentRule().family].code : ''} ${currentAction()?.label ?? ''}`;
    state.history.push(result);
    state.lastRequest = request;
    state.lastLabel = result.ruleLabel;
    renderTimeline(state.history.length - 1);
    if (!isResend) {
      $('txnId').value = (request.transactionId ?? 0) + 1;
      localStorage.setItem('frmTest.nextTxnId', $('txnId').value);
    }
    $('dateTime').value = nowLocal();
    await refreshState();
    $('amount').value = suggestAmount();
    updateHint();
  } catch (e) {
    showError('Send failed: ' + e.message);
  } finally {
    buttons.forEach(b => b.disabled = false);
  }
}

async function resetAccount() {
  const accountId = $('account').value;
  if (!accountId) return;
  if (!confirm(`Are you sure?\n\nThis clears account ${accountId}'s live rule state (its account summary row).\nAlerts and rules are not touched.`)) return;
  showError(null);
  try {
    const r = await api(`/api/reset/${accountId}`, { method: 'POST' });
    flash(`Account ${r.accountId}: rule state cleared.`);
    await refreshState();
    $('amount').value = suggestAmount();
    updateHint();
  } catch (e) {
    showError('Reset failed: ' + e.message);
  }
}

async function runJob(name, label, button) {
  showError(null);
  const buttons = ['runAccountJobBtn', 'runCustomerJobBtn'].map($);
  buttons.forEach(b => b.disabled = true);
  const original = button.textContent;
  button.innerHTML = '<span class="spinner"></span>Running…';
  const started = Date.now();
  const tick = () => `<div class="job-banner job-running"><span class="spinner"></span>${esc(label)} is running… ${Math.floor((Date.now() - started) / 1000)}s</div>`;
  $('jobResult').innerHTML = tick();
  const timer = setInterval(() => { $('jobResult').innerHTML = tick(); }, 1000);
  try {
    const runAt = $('jobRunAt').value || null;
    const r = await api(`/api/jobs/${name}`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ RunAt: runAt }) });
    clearInterval(timer);
    if (r.runAt) r.lines.push(`FRM_JOB_STATE: lastRunAt and updatedAt set to ${r.runAt} on ${r.stateRowsSet} row(s)`);
    const lines = r.lines.map(l => `<div class="${/ failed/.test(l) ? 'hint-bad' : ''}">${esc(l)}</div>`).join('');
    const banner = r.failed
      ? `<div class="job-banner job-bad">✗ ${esc(label)} finished with a failed step (${r.seconds}s)</div>`
      : `<div class="job-banner job-ok">✓ ${esc(label)} ran successfully (${r.seconds}s)</div>`;
    $('jobResult').innerHTML = `${banner}<div class="job-out">${lines || '<div class="muted">no output</div>'}</div>`;
    flash(r.failed ? `${label} finished with a failed step` : `${label} ran successfully`, r.failed);
    await refreshState();
  } catch (e) {
    clearInterval(timer);
    $('jobResult').innerHTML = `<div class="job-banner job-bad">✗ ${esc(label)} failed</div>`;
    flash(`${label} failed`, true);
    showError(`${label} failed: ` + e.message);
  } finally {
    button.textContent = original;
    buttons.forEach(b => b.disabled = false);
  }
}

async function deleteAllAlerts() {
  const typed = prompt('This deletes EVERY alert in FRM_DB (all accounts, all rules, batch EWS alerts too) with its evidence, investigation and document rows.\nIt cannot be undone.\n\nType DELETE to continue:');
  if (typed === null) return;
  if (typed !== 'DELETE') { showError('Not deleted: you must type DELETE exactly.'); return; }
  showError(null);
  $('deleteAlertsBtn').disabled = true;
  try {
    const r = await api('/api/alerts/delete-all', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ Confirm: typed }) });
    flash(`Deleted ${r.alerts} alert(s), ${r.evidence} evidence row(s), ${r.investigations} investigation row(s), ${r.documents} document row(s).`);
  } catch (e) {
    showError('Delete alerts failed: ' + e.message);
  } finally {
    $('deleteAlertsBtn').disabled = false;
  }
}

// ---------- side panel ----------

function familyStateText(code, s) {
  const map = { 'A1.1': 'moneyPassesStraightThrough', 'A1.4': 'cashInDigitalOut', 'A1.5': 'digitalCreditAtmCashOut' };
  if (code === 'A1.7') {
    if (!s || s.smallCashDepositFirstTxnId == null) return 'no small cash deposits counted';
    return `${s.smallCashDepositCount} small cash deposit(s) since ${when(s.smallCashDepositStartAt)}, total ${rs(s.smallCashDepositSum)}`;
  }
  const f = FAMILIES[map[code]];
  if (!s || s[f.slot + 'TxnId'] == null) return `no ${f.creditWord} recorded`;
  const credit = Number(s[f.slot + 'Amount']), out = Number(s[f.sum] || 0);
  const pct = credit ? Math.round(out * 10000 / credit) / 100 : 0;
  return `${f.creditWord} ${rs(credit)} on ${when(s[f.slot + 'At'])} (txn ${s[f.slot + 'TxnId']}); ${f.outWord} since: ${rs(out)} = ${pct}%`;
}

function summaryTable(row) {
  if (!row) return '<p class="muted">No FRM_ACCOUNT_SUMMARY row.</p>';
  let html = '<table>';
  for (const [title, fields] of SUMMARY_GROUPS) {
    html += `<tr class="grp-title"><td colspan="2">${title}</td></tr>`;
    for (const f of fields) html += `<tr><td>${f}</td><td class="num">${row[f] ?? '<span class="muted">null</span>'}</td></tr>`;
  }
  return html + '</table>';
}

async function refreshState() {
  const accountId = $('account').value;
  if (!accountId) return;
  try {
    const s = await api(`/api/state/${accountId}`);
    state.summary = s.summary;
    $('sideState').innerHTML = `<p class="muted">Account id ${esc(accountId)}</p>` +
      ['A1.1', 'A1.4', 'A1.5', 'A1.7'].map(c => `<div class="state-line"><b>${c}</b> ${esc(familyStateText(c, s.summary))}</div>`).join('');
    $('sideSummary').innerHTML = summaryTable(s.summary);
    updateHint();
  } catch (e) {
    showError('Could not read account state: ' + e.message);
  }
}

// ---------- rules table ----------

function plainWords(leaf) {
  const family = familyOf(leaf.function);
  if (family) return ruleSentence({ leaf, family }).replace(/<[^>]+>/g, '');
  const params = Object.entries(leaf.parameters || {}).map(([k, v]) => `${k}=${v}`).join(', ');
  return `${leaf.function}(${params})${leaf.relation ? ` ${leaf.relation} ${leaf.value}` : ''}`;
}

function renderRulesTable() {
  if (!state.rules.length) { $('rules').innerHTML = '<p class="muted">No active rules.</p>'; return; }
  $('rules').innerHTML = '<table><tr><th>Id</th><th>Code</th><th>Name</th><th>Ver</th><th>Severity</th><th>Effective from</th><th>Function</th><th>Meaning</th></tr>' +
    state.rules.map(r => r.leaves.map((leaf, i) => `<tr>${i === 0 ? `<td rowspan="${r.leaves.length}">${r.id}</td><td rowspan="${r.leaves.length}">${esc(r.code)}</td><td rowspan="${r.leaves.length}">${esc(r.name)}</td><td rowspan="${r.leaves.length}">${esc(r.versionNo)}</td><td rowspan="${r.leaves.length}">${esc(r.severity)}</td><td rowspan="${r.leaves.length}">${esc(r.effectiveFrom)}${r.notLiveUntil ? `<div class="warn">rule not live until ${esc(r.notLiveUntil)}</div>` : ''}</td>` : ''}` +
      `<td>${esc(leaf.function)}${leaf.isLive ? '' : ' <span class="tag no">not live</span>'}</td><td>${esc(plainWords(leaf))}</td></tr>`).join('')).join('') + '</table>';
}

async function loadRules() {
  try {
    state.rules = await api('/api/rules');
    renderRulesTable();
    renderRuleOptions();
  } catch (e) {
    showError('Could not load rules: ' + e.message);
  }
}

// ---------- 3. result ----------

function diffTable(before, after) {
  let html = '<table><tr><th>Field</th><th class="num">Before</th><th class="num">After</th></tr>';
  let changes = 0;
  for (const [title, fields] of SUMMARY_GROUPS) {
    const rows = fields.map(f => {
      const b = before ? before[f] : null, a = after ? after[f] : null;
      const changed = JSON.stringify(b ?? null) !== JSON.stringify(a ?? null);
      if (changed) changes++;
      return { f, b, a, changed };
    });
    if (!rows.some(x => x.changed)) continue;
    html += `<tr class="grp-title"><td colspan="3">${title}</td></tr>` +
      rows.map(x => `<tr class="${x.changed ? 'changed' : ''}"><td>${x.f}</td><td class="num">${x.b ?? '<span class="muted">null</span>'}</td><td class="num">${x.a ?? '<span class="muted">null</span>'}</td></tr>`).join('');
  }
  return { html: changes ? html + '</table>' : '<p class="muted">No A1 field changed.</p>', changes };
}

function evidenceTable(rows) {
  if (!rows?.length) return '<p class="muted">No evidence rows.</p>';
  return '<table><tr><th>Txn id</th><th>Type</th><th class="num">Amount</th><th>Time</th><th>Mode</th><th>Channel</th></tr>' +
    rows.map(e => {
      const d = e.additionalData || {};
      return `<tr><td>${e.sourceRecordId}</td><td>${esc(enumName(ENUMS.type, d.type))}</td><td class="num">${rs(d.amount)}</td>` +
        `<td>${esc(when(d.transactionDateTime))}</td><td>${esc(enumName(ALL_MODES, d.modeOfTransaction))}</td><td>${esc(enumName(ALL_CHANNELS, d.channel))}</td></tr>`;
    }).join('') + '</table>';
}

function rawResponse(r) {
  if (!r.Response) return r.ResponseText ?? '';
  return JSON.stringify(r.Response, (k, v) => /txn24h/i.test(k) ? undefined : v, 2);
}

function step(n, cls, title, body, open) {
  return `<details class="step ${cls}" ${open ? 'open' : ''}><summary><span class="n">${n}</span>${title}</summary><div class="step-body">${body}</div></details>`;
}

function renderTimeline(index) {
  state.shownIndex = index;
  const r = state.history[index];
  const req = r.request;
  const body = r.Response?.responseBody || {};
  const routing = r.Routing || { rules: [] };
  const matched = body.matchedRules || [];
  const failed = r.Errors?.length > 0;
  const decision = body.decision ?? 'n/a';
  $('timelineTitle').textContent = `txn ${req.transactionId}${r.IsResend ? ' (resend)' : ''} · ${r.sentAt}`;

  // Headline in plain words
  const what = `${ENUMS.type[req.type]} ${rs(req.amount)} by ${enumName(ENUMS.mode, req.modeOfTransaction)} / ${enumName(ENUMS.channel, req.channel)} on account ${req.account_Id}`;
  const ruleLines = routing.rules.filter(x => x.selected).map(rule => {
    const m = matched.find(x => x.ruleId === rule.ruleId);
    const a = m?.alertId ? r.Alerts.find(x => x.id === m.alertId) : null;
    if (a) return `<li class="hl-alert">Rule #${rule.ruleId} ${esc(rule.name)}: <b>ALERT #${a.id}</b> (value ${esc(a.alertValue)}, threshold ${num(a.thresholdValue)})</li>`;
    if (m) return `<li class="hl-dup">Rule #${rule.ruleId} ${esc(rule.name)}: matched, <b>no new alert</b> (duplicate transactionId or no assignee)</li>`;
    return `<li>Rule #${rule.ruleId} ${esc(rule.name)}: checked, not matched</li>`;
  });
  const skipped = routing.rules.filter(x => !x.selected).length;
  const d = r.SummaryUpdateRan ? diffTable(r.SummaryBefore, r.SummaryAfter) : null;
  let html = failed ? `<div class="errorbox" style="margin:0 0 8px">${r.Errors.map(esc).join('\n')}</div>` : '';
  html += `<div class="headline"><div class="hl-top"><span class="badge big ${esc(decision)}">${esc(decision)}</span><span>${esc(what)}</span></div>` +
    `<ul>${ruleLines.join('') || '<li>No rule was started by this transaction.</li>'}${skipped ? `<li class="muted">${skipped} other rule(s) not started (wrong transaction type).</li>` : ''}` +
    `<li>Account summary: ${r.SummaryUpdateRan ? `${d.changes} field(s) changed` : 'not updated'}</li></ul></div>`;

  html += step(1, failed ? 'err' : 'ok', `Request sent to FRM <span class="muted">HTTP ${esc(r.ResponseStatus ?? 'no response')}, ${r.CallMilliseconds} ms</span>`,
    `<pre>${esc(r.RequestJson)}</pre><details><summary>raw response</summary><pre>${esc(rawResponse(r))}</pre></details>`);

  html += step(2, routing.rulesSelected ? 'ok' : 'skip', `Rules: ${esc(body.rulesActive ?? routing.rulesActive)} active, ${esc(body.rulesSelected ?? routing.rulesSelected)} started <span class="muted">(transaction is ${esc(routing.txnClass)})</span>`,
    '<table><tr><th>Rule</th><th>Needs</th><th>Started?</th></tr>' + routing.rules.map(rule => rule.leaves.map((l, i) =>
      `<tr>${i === 0 ? `<td rowspan="${rule.leaves.length}">#${rule.ruleId} ${esc(rule.name)}</td>` : ''}<td>${esc(l.trigger ?? 'not live')}${l.amountCheck ? `<br><span class="muted">${esc(l.amountCheck)}</span>` : ''}</td>` +
      `<td><span class="tag ${l.runs ? 'yes' : 'no'}">${l.runs ? 'yes' : 'no'}</span></td></tr>`).join('')).join('') + '</table>');

  html += step(3, 'ok', 'State before (FRM_ACCOUNT_SUMMARY)',
    ['A1.1', 'A1.4', 'A1.5', 'A1.7'].map(c => `<div class="state-line"><b>${c}</b> ${esc(familyStateText(c, r.SummaryBefore))}</div>`).join(''));

  const alertCount = r.Alerts.length;
  html += step(4, alertCount ? 'alert' : matched.length ? 'warn' : 'skip', `Alerts saved: ${alertCount}`,
    alertCount
      ? r.Alerts.map(a => `<div class="kv"><b>Alert</b><span>#${a.id}, rule #${a.rule_Id} ${esc(a.ruleCode)}</span><b>Value / threshold</b><span>${esc(a.alertValue)} / ${num(a.thresholdValue)}</span>` +
          `<b>Assigned to</b><span>${esc(a.assigneeUserName ?? '')} (user ${esc(a.assignee_Id)})</span><b>Status</b><span>${esc(a.status)}, ${esc(a.severity)}</span></div>` +
          `<div class="muted" style="margin-top:6px">Evidence (transactions behind the alert):</div>${evidenceTable(a.evidence)}`).join('<hr>')
      : `<p class="muted">No new alert.</p>`, alertCount > 0);

  if (!r.SummaryUpdateRan) {
    const reason = !r.UpdateSummaryRequested ? (r.IsResend ? 'Resend: summary update is always off.' : 'Checkbox was off.') : 'Evaluate failed, so the update was not run.';
    html += step(5, 'skip', 'Account summary: not updated', `<p class="muted">${reason}</p>`);
  } else {
    html += step(5, d.changes ? 'ok' : 'warn', `Account summary updated: ${d.changes} field(s) changed`, d.html, d.changes > 0);
  }

  const stages = Object.entries(body.stageMilliseconds || {}).filter(([k]) => !/txn24h/i.test(k)).map(([k, v]) => `<span class="tag">${esc(k)} ${v} ms</span>`).join(' ');
  html += step(6, 'skip', `Timing: FRM ${esc(body.elapsedMilliseconds ?? '?')} ms`, stages || '-');

  $('timeline').innerHTML = html;
  renderHistory();
}

function renderHistory() {
  if (!state.history.length) return;
  $('history').innerHTML = '<table><tr><th>Time</th><th>Txn id</th><th>Account</th><th>What</th><th class="num">Amount</th><th>Decision</th><th>Alerts</th></tr>' +
    state.history.map((r, i) => {
      const b = r.Response?.responseBody || {};
      return `<tr class="clickable ${i === state.shownIndex ? 'selected' : ''}" data-i="${i}"><td>${esc(r.sentAt)}</td><td>${r.request.transactionId}${r.IsResend ? ' <span class="tag dup">resend</span>' : ''}</td>` +
        `<td>${r.request.account_Id}</td><td>${esc(r.ruleLabel)}</td><td class="num">${rs(r.request.amount)}</td>` +
        `<td>${r.Errors?.length ? '<span class="warn">error</span>' : `<span class="badge ${esc(b.decision)}">${esc(b.decision ?? '')}</span>`}</td><td>${esc((b.alertIds || []).join(', ') || '-')}</td></tr>`;
    }).reverse().join('') + '</table>';
}

// ---------- start ----------

async function init() {
  fillSelect('type', ENUMS.type);
  fillSelect('category', ENUMS.category);
  fillSelect('channel', ENUMS.channel);
  fillSelect('mode', ENUMS.mode);
  $('frmUrl').value = localStorage.getItem('frmTest.url') || 'http://localhost:5007';
  $('dateTime').value = nowLocal();

  $('account').onchange = onAccountChange;
  $('produceBtn').onclick = produce;
  $('rule').onchange = onRuleChange;
  $('action').onchange = onActionChange;
  $('nowBtn').onclick = () => { $('dateTime').value = nowLocal(); updateHint(); };
  ['amount', 'dateTime', 'mode', 'channel', 'type', 'updateSummary'].forEach(id => $(id).addEventListener('input', updateHint));
  ['mode', 'channel', 'type', 'updateSummary'].forEach(id => $(id).addEventListener('change', updateHint));
  $('refreshState').onclick = refreshState;
  $('reloadRules').onclick = e => { e.preventDefault(); loadRules(); };
  $('sendBtn').onclick = () => {
    const req = buildRequest();
    if (!req.account_Id || !req.transactionId || !(req.amount > 0)) { showError('Pick an account and enter an amount above 0.'); return; }
    send(req, $('updateSummary').checked, false);
  };
  $('resendBtn').onclick = () => {
    if (!state.lastRequest) { showError('Nothing sent yet.'); return; }
    send(state.lastRequest, false, true);
  };
  $('resetBtn').onclick = resetAccount;
  $('deleteAlertsBtn').onclick = deleteAllAlerts;
  $('runAccountJobBtn').onclick = () => runJob('account-summary', 'Account summary job', $('runAccountJobBtn'));
  $('runCustomerJobBtn').onclick = () => runJob('customer-summary', 'Customer summary job', $('runCustomerJobBtn'));
  $('history').addEventListener('click', e => {
    const tr = e.target.closest('tr[data-i]');
    if (tr) renderTimeline(parseInt(tr.dataset.i, 10));
  });

  try {
    const info = await api('/api/info');
    $('dbLabel').textContent = `DB ${info.database} · ${info.today}`;
    const stored = parseInt(localStorage.getItem('frmTest.nextTxnId') || '0', 10);
    $('txnId').value = Math.max(info.nextTransactionId, stored || 0);
    await loadRules();
    await loadAccounts();
  } catch (e) {
    showError('Startup failed: ' + e.message);
  }
}

init();
