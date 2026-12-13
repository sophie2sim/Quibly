// Each browser tab owns its sign-in. Preserve the first existing shared session once.
const authStorage = sessionStorage;
const authKeys = ['quickreplyToken', 'quickreplyRefreshToken', 'quickreplyExpiresAt', 'quickreplyEmail'];
const sessionUrl = new URL(location.href);
const startFreshSession = sessionUrl.searchParams.get('newSession') === '1';
const migrateLegacySession = !startFreshSession && !authStorage.getItem('quickreplyToken') && localStorage.getItem('quickreplyToken');
for (const key of authKeys) {
  if (startFreshSession) authStorage.removeItem(key);
  else if (migrateLegacySession && localStorage.getItem(key)) authStorage.setItem(key, localStorage.getItem(key));
  localStorage.removeItem(key);
}
if (startFreshSession) {
  sessionUrl.searchParams.delete('newSession');
  history.replaceState(null, '', sessionUrl.pathname + sessionUrl.search + sessionUrl.hash);
}

async function readAPIJSON(response) {
  const type = response.headers.get('content-type') || '';
  if (!type.includes('application/json')) {
    throw new Error(cloud ? 'The server returned an unexpected page. Check your Supabase project URL.' : 'The workspace server is unavailable. For local use, restart python3 server.py and open http://127.0.0.1:8766. For a hosted website, configure Supabase in supabase-config.js.');
  }
  return response.json();
}

let authMode = 'login';
const toast = document.querySelector('#toast');
const authScreen = document.querySelector('#auth-screen');
const appShell = document.querySelector('#app-shell');
const cloud = Boolean(window.QUICKREPLY_SUPABASE?.url && window.QUICKREPLY_SUPABASE?.anonKey);
const sb = window.QUICKREPLY_SUPABASE || {};

async function supabase(path, options = {}) {
  await refreshCloudSession();
  const token = authStorage.getItem('quickreplyToken') || sb.anonKey;
  const response = await fetch(`${sb.url}/rest/v1/${path}`, { ...options, headers: { apikey: sb.anonKey, Authorization: `Bearer ${token}`, 'Content-Type': 'application/json', ...(options.headers || {}) } });
  if (!response.ok) throw new Error((await readAPIJSON(response)).message || 'Supabase request failed');
  return response.status === 204 ? null : readAPIJSON(response);
}

function setSession(data) {
  authStorage.setItem('quickreplyToken', data.access_token);
  if (data.refresh_token) authStorage.setItem('quickreplyRefreshToken', data.refresh_token);
  if (data.expires_in) authStorage.setItem('quickreplyExpiresAt', String(Date.now() + data.expires_in * 1000));
  authStorage.setItem('quickreplyEmail', data.user.email);
}

function currentUserId() {
  const payload = authStorage.getItem('quickreplyToken').split('.')[1].replace(/-/g, '+').replace(/_/g, '/');
  return JSON.parse(atob(payload.padEnd(Math.ceil(payload.length / 4) * 4, '='))).sub;
}

async function refreshCloudSession() {
  if (!cloud) return;
  const expiry = Number(authStorage.getItem('quickreplyExpiresAt') || 0);
  if (!authStorage.getItem('quickreplyRefreshToken') || Date.now() < expiry - 60000) return;
  const response = await fetch(`${sb.url}/auth/v1/token?grant_type=refresh_token`, { method: 'POST', headers: { apikey: sb.anonKey, 'Content-Type': 'application/json' }, body: JSON.stringify({ refresh_token: authStorage.getItem('quickreplyRefreshToken') }) });
  const data = await readAPIJSON(response);
  if (!response.ok) { authStorage.removeItem('quickreplyToken'); authStorage.removeItem('quickreplyRefreshToken'); throw new Error('Your session expired. Please sign in again.'); }
  setSession(data);
}

function consumeOAuthHash() {
  if (!cloud || !location.hash.includes('access_token=')) return;
  const values = new URLSearchParams(location.hash.slice(1));
  const token = values.get('access_token');
  const email = values.get('user') ? JSON.parse(values.get('user')).email : '';
  if (token) {
    authStorage.setItem('quickreplyToken', token);
    if (values.get('refresh_token')) authStorage.setItem('quickreplyRefreshToken', values.get('refresh_token'));
    if (values.get('expires_in')) authStorage.setItem('quickreplyExpiresAt', String(Date.now() + Number(values.get('expires_in')) * 1000));
    authStorage.setItem('quickreplyEmail', email);
    history.replaceState(null, '', location.pathname + location.search);
  }
}

function authHeaders(extra = {}) {
  return { ...extra, Authorization: `Bearer ${authStorage.getItem('quickreplyToken') || ''}` };
}

function showAuth(message = '') {
  workspaces = [];
  selectedId = null;
  content.innerHTML = '';
  document.querySelector('#sidebar-workspaces').innerHTML = '';
  draftCache.clear();
  appShell.hidden = true;
  authScreen.hidden = false;
  document.querySelector('#auth-error').textContent = message;
  document.title = 'Quibly — Event workspaces';
  document.querySelector('#tab-account').textContent = '';
}

function showApp(email) {
  authStorage.setItem('quickreplyEmail', email);
  restoreAnswerLanguage();
  authScreen.hidden = true;
  appShell.hidden = false;
  document.querySelector('#account-name').textContent = email;
  document.querySelector('#tab-account').textContent = email;
  document.querySelector('#tab-account').title = `Signed in in this tab: ${email}`;
  document.title = `${email.split('@')[0]} · Quibly`;
  document.querySelector('#account-avatar').textContent = email[0].toUpperCase();
  loadWorkspaces();
  openPendingInvite();
}

function setAuthMode(mode) {
  authMode = mode;
  const signup = mode === 'register';
  document.querySelector('#auth-title').textContent = signup ? 'Create your account' : 'Welcome back';
  document.querySelector('#auth-copy').textContent = signup ? 'Create or join an event workspace.' : 'Sign in to your event workspaces.';
  document.querySelector('#auth-submit').textContent = signup ? 'Create account' : 'Sign in';
  document.querySelector('#auth-toggle-prompt').textContent = signup ? 'Already have an account?' : 'New to Quibly?';
  document.querySelector('#auth-toggle').textContent = signup ? 'Sign in' : 'Create an account';
  document.querySelector('#auth-password').setAttribute('autocomplete', signup ? 'new-password' : 'current-password');
  document.querySelector('#auth-password').setAttribute('minlength', signup ? '10' : '1');
  const confirmation = document.querySelector('#confirm-password-field');
  const confirmationInput = document.querySelector('#confirm-password');
  confirmation.hidden = !signup;
  confirmationInput.required = signup;
  confirmationInput.value = '';
  document.querySelector('#auth-password').type = 'password';
  confirmationInput.type = 'password';
  document.querySelector('#password-toggle').textContent = 'Show';
  document.querySelector('#password-toggle').setAttribute('aria-pressed', 'false');
  document.querySelector('#auth-error').textContent = '';
}

function escapeHTML(value) {
  return String(value).replace(/[&<>"']/g, char => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[char]);
}

function showToast(message) {
  toast.textContent = message;
  toast.classList.add('show');
  setTimeout(() => toast.classList.remove('show'), 2200);
}

document.querySelector('#auth-toggle').addEventListener('click', () => setAuthMode(authMode === 'login' ? 'register' : 'login'));
document.querySelector('#password-toggle').addEventListener('click', () => {
  const password = document.querySelector('#auth-password');
  const confirmation = document.querySelector('#confirm-password');
  const reveal = password.type === 'password';
  password.type = reveal ? 'text' : 'password';
  confirmation.type = reveal ? 'text' : 'password';
  document.querySelector('#password-toggle').textContent = reveal ? 'Hide' : 'Show';
  document.querySelector('#password-toggle').setAttribute('aria-pressed', String(reveal));
});
document.querySelector('#auth-form').addEventListener('submit', async event => {
  event.preventDefault();
  const email = document.querySelector('#auth-email').value.trim().toLowerCase();
  const password = document.querySelector('#auth-password').value;
  if (authMode === 'register' && password !== document.querySelector('#confirm-password').value) {
    document.querySelector('#auth-error').textContent = 'The passwords do not match.';
    return;
  }
  const button = document.querySelector('#auth-submit');
  button.disabled = true;
  button.textContent = authMode === 'register' ? 'Creating account…' : 'Signing in…';
  document.querySelector('#auth-error').textContent = '';
  try {
    let data;
    if (cloud) {
      const response = await fetch(`${sb.url}/auth/v1/${authMode === 'register' ? `signup?redirect_to=${encodeURIComponent(new URL('./', location.href).href)}` : 'token?grant_type=password'}`, { method: 'POST', headers: { apikey: sb.anonKey, 'Content-Type': 'application/json' }, body: JSON.stringify({ email, password }) });
      data = await readAPIJSON(response);
      if (!response.ok) throw new Error(data.msg || data.message || data.error_description || 'Could not sign in');
      if (authMode === 'register' && !data.access_token) { document.querySelector('#auth-error').textContent = 'Check your inbox and confirm your email, then sign in.'; return; }
      setSession(data);
    } else {
      const response = await fetch(`/api/auth/${authMode}`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ email, password }) });
      data = await readAPIJSON(response);
      if (!response.ok) throw new Error(data.error || 'Could not sign in');
      authStorage.setItem('quickreplyToken', data.token); authStorage.setItem('quickreplyEmail', data.user.email);
    }
    document.querySelector('#auth-password').value = '';
    showApp(data.user.email);
  } catch (error) {
    document.querySelector('#auth-error').textContent = error.message || 'Could not connect to the server.';
  } finally {
    button.disabled = false;
    button.textContent = authMode === 'register' ? 'Create account' : 'Sign in';
  }
});

document.querySelector('#logout').addEventListener('click', async () => {
  try { if (cloud) await fetch(`${sb.url}/auth/v1/logout?scope=local`, { method: 'POST', headers: { apikey: sb.anonKey, Authorization: `Bearer ${authStorage.getItem('quickreplyToken')}` } }); else await fetch('/api/auth/logout', { method: 'POST', headers: authHeaders() }); } catch { /* Local sign-out still works offline. */ }
  authStorage.removeItem('quickreplyToken');
  authStorage.removeItem('quickreplyRefreshToken');
  authStorage.removeItem('quickreplyExpiresAt');
  authStorage.removeItem('quickreplyEmail');
  showAuth();
});

async function initialize() {
  const localHost = ['localhost', '127.0.0.1', '[::1]'].includes(location.hostname);
  if (!cloud && !localHost) {
    showAuth('Website setup is incomplete: add the Supabase project URL and public key to supabase-config.js.');
    document.querySelector('#auth-submit').disabled = true;
    document.querySelector('#auth-toggle').disabled = true;
    return;
  }
  consumeOAuthHash();
  document.querySelector('#google-signin').hidden = !(cloud && sb.googleEnabled);
  document.querySelector('#auth-divider').hidden = !(cloud && sb.googleEnabled);
  document.querySelector('#local-note').textContent = cloud ? 'Each tab can use a different account. Keep this tab open while testing.' : 'Sign in to create or join an event workspace. Each tab has its own account.';
  document.querySelector('#google-signin').addEventListener('click', () => { location.href = `${sb.url}/auth/v1/authorize?provider=google&redirect_to=${encodeURIComponent(new URL('./', location.href).href)}`; });
  setAuthMode('login');
  const token = authStorage.getItem('quickreplyToken');
  if (!token) return showAuth();
  let response;
  try {
    if (cloud) {
      await refreshCloudSession();
      const freshToken = authStorage.getItem('quickreplyToken');
      const userResponse = await fetch(`${sb.url}/auth/v1/user`, { headers: { apikey: sb.anonKey, Authorization: `Bearer ${freshToken}` } });
      if (!userResponse.ok) { authStorage.removeItem('quickreplyToken'); return showAuth('Your session expired. Please sign in again.'); }
      const user = await readAPIJSON(userResponse); return showApp(user.email);
    }
    response = await fetch('/api/auth/me', { headers: authHeaders(), cache: 'no-store' });
  } catch {
    return showAuth('Could not reach Quibly. Start the local server and open http://127.0.0.1:8766.');
  }
  if (response.status === 401) {
    authStorage.removeItem('quickreplyToken');
    authStorage.removeItem('quickreplyEmail');
    return showAuth('Your session expired. Please sign in again.');
  }
  if (!response.ok) return showAuth('Could not load your account. Please try again.');
  try {
    const data = await readAPIJSON(response);
    showApp(data.user.email);
  } catch (error) { showAuth(error.message); }
}


setInterval(loadWorkspaces, 5000);

let workspaces = [];
let selectedId = null;
let activeTab = 'chat';
let workspaceMode = 'create';
let loadingWorkspaces = false;
const content = document.querySelector('#workspace-content');
const draftCache = new Map();
const answerFeedback = new Map();
const answerRetries = new Set();
const e = escapeHTML;

async function workspaceAPI(action, payload) {
  if (cloud) {
    try {
      return await supabase('rpc/quickreply_workspaces', {method: 'POST', body: JSON.stringify({p_action: action, p_payload: payload || {}})});
    } catch (error) {
      if (/quickreply_workspaces|schema cache/i.test(error.message)) throw new Error('Workspace database setup is missing. Run supabase/workspaces.sql in your Supabase SQL Editor.');
      throw error;
    }
  }
  const response = await fetch(action === 'list' ? '/api/workspaces' : `/api/workspaces/${action}`, {
    method: action === 'list' ? 'GET' : 'POST', headers: authHeaders({'Content-Type': 'application/json'}),
    ...(action === 'list' ? {cache: 'no-store'} : {body: JSON.stringify(payload)})
  });
  const data = await readAPIJSON(response);
  if (response.status === 401) { showAuth('Please sign in again.'); throw new Error('Sign in required'); }
  if (!response.ok) throw new Error(data.error || 'Could not update workspace.');
  return data;
}

async function loadWorkspaces() {
  if (!authStorage.getItem('quickreplyToken') || authScreen.hidden === false || loadingWorkspaces) return;
  loadingWorkspaces = true;
  try {
    const sessionToken = authStorage.getItem('quickreplyToken');
    const data = await workspaceAPI('list');
    if (authScreen.hidden === false || sessionToken !== authStorage.getItem('quickreplyToken')) return;
    const changed = JSON.stringify(workspaces) !== JSON.stringify(data.workspaces);
    workspaces = data.workspaces;
    document.querySelector('#sync-label').textContent = 'Up to date';
    if (changed || !content.innerHTML) renderWorkspaces();
  } catch (error) {
    document.querySelector('#sync-label').textContent = 'Connection unavailable';
    if (!content.innerHTML) content.innerHTML = `<div class="page-heading"><p role="alert">${e(error.message)}</p></div>`;
  } finally { loadingWorkspaces = false; }
}

function sourceCitations(question) {
  if (!Array.isArray(question.citations) || !question.citations.length) return '';
  return `<div class="answer-citations">Source: ${question.citations.map(source => {
    let url = '';
    try { const parsed = new URL(source.url); if (parsed.protocol === 'https:') url = parsed.href; } catch {}
    return url ? `<a href="${e(url)}" target="_blank" rel="noopener noreferrer">${e(source.title)}</a>` : `<span>${e(source.title)}</span>`;
  }).join(', ')}</div>`;
}
async function knowledgeAPI(action, workspaceId, payload) {
  if (!cloud) return workspaceAPI(`knowledge_${action}`, {workspaceId, ...payload});
  try {
    return await supabase('rpc/quibly_knowledge', {method:'POST', body:JSON.stringify({p_action:action,p_workspace_id:workspaceId,p_payload:payload})});
  } catch(error) {
    if (/quibly_knowledge|schema cache/i.test(error.message)) throw new Error('Knowledge setup is missing. Run supabase/knowledge.sql in your Supabase SQL Editor.');
    throw error;
  }
}
async function importKnowledgeLink(workspaceId, url) {
  if (!cloud) throw new Error('Link importing needs the hosted Supabase importer. You can paste text or upload the downloaded document here.');
  await refreshCloudSession();
  let response;
  try {
    response = await fetch(`${sb.url}/functions/v1/import-source`, {method:'POST',headers:{apikey:sb.anonKey,Authorization:`Bearer ${authStorage.getItem('quickreplyToken')}`,'Content-Type':'application/json'},body:JSON.stringify({workspaceId,url})});
  } catch { throw new Error('Could not reach the link reader. Deploy the import-source Supabase function, or upload the downloaded file.'); }
  const data = await readAPIJSON(response);
  if (!response.ok) throw new Error(data.error || data.message || 'Could not read this public link. Check that the import-source function is deployed.');
  return data;
}

async function invokeKnowledgeFunction(name, payload) {
  if (!cloud) throw new Error('Semantic search requires the hosted Supabase setup.');
  await refreshCloudSession();
  const response = await fetch(`${sb.url}/functions/v1/${name}`, {
    method: 'POST',
    headers: { apikey: sb.anonKey, Authorization: `Bearer ${authStorage.getItem('quickreplyToken')}`, 'Content-Type': 'application/json' },
    body: JSON.stringify(payload),
  });
  const data = await readAPIJSON(response);
  if (!response.ok) throw new Error(data.error || data.message || `${name} failed.`);
  return data;
}

async function prepareKnowledge(workspaceId, onProgress = () => {}) {
  let processed = 0, pending = 1, rounds = 0, status = null;
  while (pending > 0 && rounds < 60) {
    status = await invokeKnowledgeFunction('prepare-knowledge', { workspaceId });
    processed += status.processed || 0;
    pending = status.pending || 0;
    rounds++;
    onProgress(`Prepared ${processed} passages · ${pending} remaining`);
    if (!status.processed && pending > 0) throw new Error('Preparation made no progress. Check the Supabase Edge Function logs and try again.');
  }
  if (pending > 0) throw new Error(`Prepared ${processed} passages, but ${pending} remain. Click prepare again to continue.`);
  return { processed, ...(status || {}) };
}

function languageStorageKey() { return `quiblyAnswerLanguage:${authStorage.getItem('quickreplyEmail')}`; }
function preferredAnswerLanguage() { return document.querySelector('#answer-language').value || 'en'; }
function restoreAnswerLanguage() {
  const select = document.querySelector('#answer-language');
  let language = 'en';
  try { language = localStorage.getItem(languageStorageKey()) || 'en'; } catch {}
  select.value = [...select.options].some(option => option.value === language) ? language : 'en';
  select.disabled = !cloud;
  if (!cloud) select.title = 'Translated automatic answers require the hosted Supabase setup.';
}
document.querySelector('#answer-language').addEventListener('change', () => {
  try {
    localStorage.setItem(languageStorageKey(), preferredAnswerLanguage());
    showToast('Answer language saved for new automatic replies');
  } catch { showToast('Language changed for this tab, but could not be saved in this browser.'); }
});

async function semanticSearchQuestion(workspaceId, questionId) {
  if (!cloud || !questionId) return null;
  return invokeKnowledgeFunction('semantic-search', { workspaceId, questionId, language: preferredAnswerLanguage() });
}

function automaticAnswerMessage(result) {
  return ({sources_unpublished:'The event information has not been published yet. An event host needs to publish its sources.',
    no_match:'Automatic search found no source passages. Ask an event host to check the published sources and prepare automatic answers.',
    no_supported_answer:'Automatic answers could not confirm this from the published information. An event host can still reply.',
    invalid_evidence:'An answer was found, but its supporting quotation could not be verified. An event host can still reply.',
    not_applied:'The information changed while answering. Try automatic answers again.'})[result?.status] || '';
}
async function retryAutomaticAnswer(workspaceId,questionId) {
  const key=`${workspaceId}:${questionId}`;
  if(answerRetries.has(key))return;
  answerRetries.add(key);answerFeedback.set(key,'Checking published event information…');renderWorkspaces();
  try {
    const result=await semanticSearchQuestion(workspaceId,questionId);
    answerFeedback.set(key,automaticAnswerMessage(result));
    await loadWorkspaces();
  } catch(error) {answerFeedback.set(key,error.message);}
  finally {answerRetries.delete(key);renderWorkspaces();}
}
function answerRetryControls(workspace,question) {
  if(!cloud || question.answer)return '';
  const key=`${workspace.id}:${question.id}`;
  return `<p class="answer-status" role="status">${e(answerFeedback.get(key) || '')}</p><button type="button" class="secondary-button" data-retry-answer="${e(question.id)}" data-retry-workspace="${e(workspace.id)}" ${answerRetries.has(key)?'disabled':''}>${answerRetries.has(key)?'Checking…':'Try automatic answer again'}</button>`;
}

function canHost(workspace) { return Boolean(workspace?.isOwner || workspace?.isHost); }
function actionIcon(kind) {
  return kind === 'edit'
    ? '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="m15 5 4 4M4 20l5-1L20 8a2.8 2.8 0 0 0-4-4L5 15z"/></svg>'
    : '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="m15 3 6 6-4 1-4 4-1 4-3-3-6 6 6-6-3-3 4-1 4-4z"/></svg>';
}
function pinnedIds() {
  try {
    const value = JSON.parse(localStorage.getItem(`quiblyPins:${authStorage.getItem('quickreplyEmail')}`) || '[]');
    return Array.isArray(value) ? [...new Set(value.filter(id => typeof id === 'string'))] : [];
  } catch { return []; }
}
function workspaceGroups() {
  const pins = pinnedIds();
  return {
    pinned: pins.map(id => workspaces.find(w => w.id === id)).filter(Boolean),
    owned: workspaces.filter(w => canHost(w) && !pins.includes(w.id)),
    joined: workspaces.filter(w => !canHost(w) && !pins.includes(w.id))
  };
}
function workspaceActions(workspace) {
  const pinned = pinnedIds().includes(workspace.id);
  return `<button type="button" class="workspace-action ${pinned ? 'is-pinned' : ''}" data-pin="${e(workspace.id)}" aria-pressed="${pinned}" aria-label="${pinned ? 'Unpin' : 'Pin'} ${e(workspace.name)}" title="${pinned ? 'Unpin' : 'Pin'} workspace">${actionIcon('pin')}</button>${canHost(workspace) ? `<button type="button" class="workspace-action" data-edit="${e(workspace.id)}" aria-label="Edit ${e(workspace.name)}" title="Edit workspace">${actionIcon('edit')}</button>` : ''}`;
}
function renderSidebar() {
  const groups = workspaceGroups();
  document.querySelector('#workspace-home').classList.toggle('active', !selectedId);
  document.querySelector('#sidebar-workspaces').innerHTML = [
    ['pinned', 'Pinned'], ['owned', 'Hosting'], ['joined', 'Joined Workspaces']
  ].map(([key, title]) => key === 'pinned' && !groups[key].length ? '' : `<section class="sidebar-group" data-group="${key}"><h2 class="sidebar-group-title">${title}</h2>${groups[key].length ? groups[key].map(w => `<div class="sidebar-workspace ${w.id === selectedId ? 'is-current' : ''}"><button type="button" class="sidebar-workspace-open" data-open="${e(w.id)}" ${w.id === selectedId ? 'aria-current="page"' : ''} title="${e(w.name)}">${e(w.name)}</button><div class="sidebar-workspace-actions">${workspaceActions(w)}</div></div>`).join('') : '<p class="sidebar-empty">No workspaces yet</p>'}</section>`).join('');
}
function workspaceCards(items, owned) {
  if (!items.length) return `<div class="workspace-empty">${owned ? 'Create a workspace for your next event, or open a pinned event above.' : 'Join an event to ask questions, or open a pinned event above.'}</div>`;
  return `<div class="workspace-grid">${items.map(w => `<article class="workspace-card"><button type="button" class="workspace-card-open" data-open="${e(w.id)}"><span class="event-icon">▦</span><h3>${e(w.name)}</h3><p>${e(w.description || 'Your event’s questions and answers, together.')}</p></button><div class="workspace-meta"><span>${w.memberCount} members · ${w.faqs.length} FAQs</span><div class="card-workspace-actions">${workspaceActions(w)}</div></div></article>`).join('')}</div>`;
}

function renderWorkspaces() {
  const workspace = workspaces.find(w => w.id === selectedId);
  renderSidebar();
  const groups = workspaceGroups();
  document.querySelector('#breadcrumb-current').textContent = workspace?.name || 'Workspaces';
  if (!workspace) {
    content.innerHTML = `<section class="page-heading"><div><div class="eyebrow">MAKE ROOM FOR YOUR EVENT</div><h1>Your workspaces</h1><p class="subtitle">Bring people together. Answer once, help everyone.</p></div><div class="workspace-actions"><button class="secondary-button" data-dialog="join">Join</button><button class="primary-button" data-dialog="create">＋ Create workspace</button></div></section>${groups.pinned.length ? `<section class="workspace-section" data-home-group="pinned"><h2>Pinned</h2><p class="subtitle">Your favorites, in the order you pinned them.</p>${workspaceCards(groups.pinned, false)}</section>` : ''}<section class="workspace-section"><h2>Hosting</h2><p class="subtitle">Events you create or co-host.</p>${workspaceCards(groups.owned, true)}</section><section class="workspace-section"><h2>Joined Workspaces</h2><p class="subtitle">Events you’re part of.</p>${workspaceCards(groups.joined, false)}</section>`;
    return;
  }
  const host = canHost(workspace);
  if (host && activeTab === 'chat') activeTab = 'inbox';
  if (!host && ['inbox', 'team', 'knowledge'].includes(activeTab)) activeTab = 'chat';
  if (!workspace.isOwner && activeTab === 'team') activeTab = host ? 'inbox' : 'chat';
  const pending = workspace.questions.filter(q => !q.answer);
  content.innerHTML = `<section class="page-heading"><div><div class="eyebrow">${host ? (workspace.isOwner ? 'YOUR EVENT' : 'CO-HOSTING') : 'EVENT WORKSPACE'}</div><div class="workspace-title-row"><h1>${e(workspace.name)}</h1>${canHost(workspace) ? `<button type="button" class="workspace-action" data-edit="${e(workspace.id)}" aria-label="Edit workspace" title="Edit workspace">${actionIcon('edit')}</button>` : ''}</div><p class="subtitle">${e(workspace.description)}</p></div>${host ? `<div class="invite-box">Invite code <strong>${e(workspace.code)}</strong><small>Share this code with attendees</small><button type="button" class="secondary-button share-invite" data-share="${e(workspace.id)}">Show QR code</button></div>` : ''}</section><div class="workspace-tabs" role="tablist" aria-label="Workspace tabs">${[...(host ? [['inbox',`Host inbox (${pending.length})`],['knowledge','Knowledge']] : [['chat','Chat']]),['faq','FAQ'],...(workspace.isOwner ? [['team','Co-hosts']] : [])].map(([key,label]) => `<button role="tab" aria-selected="${activeTab === key}" data-tab="${key}" class="${activeTab === key ? 'selected' : ''}">${e(label)}</button>`).join('')}</div><section class="event-panel" id="event-panel"></section>`;
  const panel = document.querySelector('#event-panel');
  if (activeTab === 'knowledge') {
    QuiblyKnowledge.render(workspace, panel);
  } else if (activeTab === 'team') {
    panel.innerHTML = `<h2>Co-hosts</h2><p class="subtitle">Ask someone to join with the event invite code, then make them a co-host below. Co-hosts can read and answer all attendee questions, edit event details, and share invites. Only you can change co-host roles.</p>${Array.isArray(workspace.members) ? `<div class="host-members">${workspace.members.map(member => `<div class="host-member"><div><strong>${e(member.email)}</strong><small>${member.role === 'owner' ? 'Creator' : member.role === 'cohost' ? 'Co-host' : 'Attendee'}</small></div>${member.role === 'owner' ? '' : `<button type="button" class="secondary-button" data-cohost-user="${e(member.id)}" data-cohost-enable="${member.role !== 'cohost'}">${member.role === 'cohost' ? 'Remove co-host' : 'Make co-host'}</button>`}</div>`).join('')}</div>` : '<p class="workspace-empty">Co-host setup is not enabled for this workspace database yet.</p>'}`;
  } else if (activeTab === 'faq') {
    panel.innerHTML = `<h2>Frequently asked questions</h2><p class="subtitle">Approved answers appear here after 8 matching questions from at least 2 people.</p>${workspace.faqs.length ? workspace.faqs.map(f => `<article class="faq-item"><span class="status-pill">Asked ${f.count} times</span><h3>${e(f.question)}</h3><p class="message-text">${e(f.answer)}</p></article>`).join('') : '<div class="workspace-empty">No FAQs yet. Repeated attendee questions with approved answers will appear here.</div>'}`;
  } else if (activeTab === 'inbox') {
    panel.innerHTML = `<h2>Review & reply</h2><p class="subtitle">Review questions that need a human reply. Published knowledge can answer questions automatically with source citations. Your replies still become saved suggestions for this event.</p>${pending.length ? pending.map(q => `<article class="question-item"><small>${e(q.author)} · ${e(new Date(q.createdAt).toLocaleString())}</small><h3>${e(q.text)}</h3><form data-answer="${e(q.id)}"><label class="field-label" for="draft-${e(q.id)}">${q.suggestion ? 'Suggested draft from a saved answer' : 'Write your first answer'}</label><textarea id="draft-${e(q.id)}" name="answer" rows="3" maxlength="5000" required>${e(draftCache.get(q.id) ?? q.suggestion)}</textarea><button class="primary-button">Approve & send</button></form></article>`).join('') : '<div class="workspace-empty">You’re all caught up. New questions will appear here.</div>'}`;
  } else {
    const mine = workspace.questions.filter(q => q.author === authStorage.getItem('quickreplyEmail'));
    panel.innerHTML = `<h2>Chat with the event team</h2><p class="subtitle">Your questions and replies are private to you and the event hosts. Automatic replies give just the relevant facts in your selected answer language, with source citations. Other questions go to the hosts.</p><div class="chat-history">${mine.length ? mine.map(q => `<article class="chat-thread"><div class="chat-question"><small>You · ${e(new Date(q.createdAt).toLocaleString())}</small><p class="message-text">${e(q.text)}</p></div><div class="chat-answer"><small>${q.answerKind === 'source' ? 'Source-based answer · automatic' : q.answerKind === 'saved' ? 'Host-approved answer · automatic' : 'Event team'}</small><p class="message-text" dir="auto">${e(q.answer || 'Waiting for an event host to review and reply…')}</p>${sourceCitations(q)}${answerRetryControls(workspace,q)}</div></article>`).join('') : '<div class="workspace-empty">Ask about schedules, location, tickets, or anything else about this event.</div>'}</div><form id="ask-form" class="ask-form"><label class="field-label" for="chat-question">Your question</label><textarea id="chat-question" name="text" rows="2" maxlength="500" placeholder="Ask a question about this event…" required>${e(draftCache.get(`ask-${workspace.id}`) || '')}</textarea><button class="primary-button">Send question →</button></form>`;
  }
  if (activeTab === 'inbox') {
    const automatic = workspace.questions.filter(q => ['source', 'saved'].includes(q.answerKind));
    if (automatic.length) panel.insertAdjacentHTML('beforeend', `<details class="automatic-history"><summary>Automatically answered (${automatic.length})</summary>${automatic.map(q=>`<article class="question-item"><h3>${e(q.text)}</h3><p class="message-text" dir="auto">${e(q.answer)}</p>${sourceCitations(q)}</article>`).join('')}</details>`);
  }
}

function openWorkspaceDialog(mode) {
  QuiblyInvites.stopCamera();
  workspaceMode = mode;
  document.querySelector('#workspace-form').reset();
  document.querySelector('#workspace-error').textContent = '';
  document.querySelector('#workspace-dialog-title').textContent = mode === 'create' ? 'Create an event workspace' : 'Join an event workspace';
  document.querySelector('#submit-workspace').textContent = mode === 'create' ? 'Create workspace' : 'Join workspace';
  document.querySelector('#create-fields').hidden = mode !== 'create';
  document.querySelector('#join-fields').hidden = mode !== 'join';
  document.querySelector('#event-name').required = mode === 'create';
  document.querySelector('#invite-code').required = mode === 'join';
  QuiblyInvites.setMethod('code');
  document.querySelector('#submit-workspace').hidden = false;
  document.querySelector('#invite-code').required = mode === 'join';
  const dialog = document.querySelector('#workspace-dialog');
  if (!dialog.open) dialog.showModal();
}

document.querySelector('#workspace-home').addEventListener('click', () => {selectedId = null; renderWorkspaces();});
document.querySelector('#cancel-workspace').addEventListener('click', () => document.querySelector('#workspace-dialog').close());
document.querySelector('#workspace-form').addEventListener('submit', async event => {
  event.preventDefault();
  const button = document.querySelector('#submit-workspace'); button.disabled = true;
  try {
    const data = await workspaceAPI(workspaceMode, {name: document.querySelector('#event-name').value, description: document.querySelector('#event-description').value, code: document.querySelector('#invite-code').value});
    selectedId = data.workspace.id; activeTab = canHost(data.workspace) ? 'inbox' : 'chat';
    document.querySelector('#workspace-dialog').close();
    await loadWorkspaces(); renderWorkspaces();
  } catch (error) { document.querySelector('#workspace-error').textContent = error.message; }
  finally { button.disabled = false; }
});
document.querySelector('#app-shell').addEventListener('click', event => {
  const target = event.target.closest('button'); if (!target) return;
  if (target.dataset.pin) {
    const pins = pinnedIds();
    const id = target.dataset.pin;
    if (!workspaces.some(w => w.id === id)) return;
    const next = pins.includes(id) ? pins.filter(value => value !== id) : [...pins, id];
    try {
      localStorage.setItem(`quiblyPins:${authStorage.getItem('quickreplyEmail')}`, JSON.stringify(next));
      renderWorkspaces();
    } catch { showToast('Could not save pins. Check your browser storage settings.'); }
  }
  if (target.dataset.retryAnswer) {void retryAutomaticAnswer(target.dataset.retryWorkspace,target.dataset.retryAnswer);return;}
  if (target.dataset.cohostUser) updateCohost(target);
  if (target.dataset.edit) openEditWorkspace(target.dataset.edit);
  if (target.dataset.share) {
    const workspace = workspaces.find(w => w.id === target.dataset.share && canHost(w));
    if (workspace) QuiblyInvites.showShare(workspace);
  }
  if (target.dataset.dialog) openWorkspaceDialog(target.dataset.dialog);
  if (target.dataset.open) { selectedId = target.dataset.open; activeTab = canHost(workspaces.find(w => w.id === selectedId)) ? 'inbox' : 'chat'; renderWorkspaces(); }
  if (target.dataset.tab) { activeTab = target.dataset.tab; renderWorkspaces(); }
});
content.addEventListener('input', event => {
  const questionId = event.target.closest('[data-answer]')?.dataset.answer;
  if (questionId) draftCache.set(questionId, event.target.value);
  if (event.target.id === 'chat-question') draftCache.set(`ask-${selectedId}`, event.target.value);
});
content.addEventListener('submit', async event => {
  event.preventDefault();
  const form = event.target; const button = form.querySelector('button'); button.disabled = true;
  const questionId = form.dataset.answer;
  const workspaceId = selectedId;
  try {
    const result = await workspaceAPI(questionId ? 'answer' : 'ask', {workspaceId, ...(questionId ? {questionId, answer: form.elements.answer.value} : {text: form.elements.text.value})});
    draftCache.delete(questionId || `ask-${workspaceId}`);
    let searchResult = null, answerError = '';
    if (!questionId && cloud) {
      const submitted = result.workspace?.questions?.slice(-1)[0];
      if (submitted?.id) {
        try {
          searchResult = await semanticSearchQuestion(workspaceId, submitted.id);
          answerFeedback.set(`${workspaceId}:${submitted.id}`,automaticAnswerMessage(searchResult));
        } catch (error) {
          answerError = error.message;
          answerFeedback.set(`${workspaceId}:${submitted.id}`,answerError);
        }
      }
    }
    await loadWorkspaces(); renderWorkspaces();
    const latest = workspaces.find(w => w.id === workspaceId)?.questions?.slice(-1)[0];
    showToast(questionId ? 'Reply sent and saved for this event' : answerError ||
      (latest?.answer || searchResult?.status === 'answered' ? 'Answered from event information' : 'Sent to hosts: no supported answer found'));
  } catch (error) { showToast(error.message); }
  finally { button.disabled = false; }
});

async function updateCohost(button) {
  const workspaceId = selectedId;
  const userId = button.dataset.cohostUser;
  const enabled = button.dataset.cohostEnable === 'true';
  button.disabled = true;
  try {
    const data = cloud
      ? await supabase('rpc/quibly_set_cohost', {method: 'POST', body: JSON.stringify({p_workspace_id: workspaceId, p_user_id: userId, p_is_cohost: enabled})})
      : await workspaceAPI('set_cohost', {workspaceId, userId, isCohost: enabled});
    workspaces = workspaces.map(w => w.id === data.workspace.id ? data.workspace : w);
    renderWorkspaces();
    showToast(enabled ? 'Co-host added' : 'Co-host removed');
  } catch (error) {
    showToast(/quibly_set_cohost|schema cache/i.test(error.message)
      ? 'Co-hosts need a database update. Run supabase/cohosts.sql in Supabase SQL Editor.' : error.message);
  } finally { button.disabled = false; }
}
let editingWorkspaceId = null;
function openEditWorkspace(id) {
  const workspace = workspaces.find(w => w.id === id && canHost(w));
  if (!workspace) return;
  editingWorkspaceId = id;
  document.querySelector('#edit-event-name').value = workspace.name;
  document.querySelector('#edit-event-description').value = workspace.description;
  document.querySelector('#edit-workspace-error').textContent = '';
  document.querySelector('#edit-workspace-dialog').showModal();
}
document.querySelector('#cancel-edit-workspace').addEventListener('click', () => document.querySelector('#edit-workspace-dialog').close());
document.querySelector('#edit-workspace-form').addEventListener('submit', async event => {
  event.preventDefault();
  const button = document.querySelector('#save-workspace');
  button.disabled = true;
  const name = document.querySelector('#edit-event-name').value.trim();
  const description = document.querySelector('#edit-event-description').value.trim();
  try {
    if (!name) throw new Error('Enter an event name.');
    const data = cloud
      ? await supabase('rpc/quibly_edit_workspace', {method: 'POST', body: JSON.stringify({p_workspace_id: editingWorkspaceId, p_name: name, p_description: description})})
      : await workspaceAPI('edit', {workspaceId: editingWorkspaceId, name, description});
    workspaces = workspaces.map(w => w.id === data.workspace.id ? data.workspace : w);
    document.querySelector('#edit-workspace-dialog').close();
    renderWorkspaces();
    showToast('Workspace updated');
  } catch (error) {
    document.querySelector('#edit-workspace-error').textContent = /quibly_edit_workspace|schema cache/i.test(error.message)
      ? 'Editing needs a database update. Run supabase/workspace_edit.sql in the Supabase SQL Editor, then try saving again.'
      : error.message;
  } finally { button.disabled = false; }
});
function openPendingInvite() {
  if (!authScreen.hidden) return;
  const code = QuiblyInvites.takeInvite();
  if (code) {
    openWorkspaceDialog('join');
    document.querySelector('#invite-code').value = code;
  }
}
QuiblyInvites.init(code => {
  QuiblyInvites.setMethod('code');
  document.querySelector('#invite-code').value = code;
  document.querySelector('#workspace-error').textContent = 'Invite found. Select Join workspace to continue.';
  document.querySelector('#submit-workspace').focus();
});
window.addEventListener('quibly:invite', openPendingInvite);
QuiblyKnowledge.configure({api:knowledgeAPI,importLink:importKnowledgeLink,prepare:prepareKnowledge,answerSettings:(workspaceId,mode)=>invokeKnowledgeFunction('semantic-search',{action:'settings',workspaceId,...(mode?{mode}:{})}),changed:loadWorkspaces});
initialize();
