// Deploy as the Supabase Edge Function "import-source" with gateway JWT checking off.
// This function verifies the caller with Supabase Auth and checks the host role itself.
import { parseHTML } from 'npm:linkedom@0.18.15';

function publicAddress(ip: string): boolean {
  if (ip.includes(':')) return /^[23][0-9a-f]{3}:/i.test(ip) && !/^2001:db8:/i.test(ip);
  const parts = ip.split('.').map(Number);
  if (parts.length !== 4 || parts.some(x => !Number.isInteger(x) || x < 0 || x > 255)) return false;
  const [a,b,c] = parts;
  return !(a === 0 || a === 10 || a === 127 || a >= 224 || (a === 169 && b === 254) ||
    (a === 172 && b >= 16 && b <= 31) || (a === 192 && (b === 168 || (b === 0 && (c === 0 || c === 2)))) ||
    (a === 100 && b >= 64 && b <= 127) || (a === 198 && (b === 18 || b === 19 || (b === 51 && c === 100))) ||
    (a === 203 && b === 0 && c === 113));
}
async function checkUrl(value: string): Promise<URL> {
  const url = new URL(value);
  if (url.protocol !== 'https:' || (url.port && url.port !== '443') || url.username || url.password)
    throw new Error('Use a public HTTPS link without login credentials.');
  const host = url.hostname.toLowerCase();
  if (!host.includes('.') || /^[\d.]+$/.test(host) || host.includes(':') || /\.(local|internal|localhost)$/.test(host))
    throw new Error('Only public website and document links can be imported.');
  const records = await Promise.allSettled([Deno.resolveDns(host,'A'),Deno.resolveDns(host,'AAAA')]);
  const addresses = records.flatMap(r => r.status === 'fulfilled' ? r.value : []);
  if (!addresses.length || !addresses.every(publicAddress)) throw new Error('That link is not a public website.');
  return url;
}
async function readLimited(response: Response): Promise<Uint8Array> {
  const reader = response.body?.getReader();
  if (!reader) throw new Error('This link returned no readable content.');
  const buffers: Uint8Array[] = []; let total = 0;
  try {
    while (true) {
      const next = await reader.read(); if (next.done) break;
      total += next.value.byteLength;
      if (total > 8 * 1024 * 1024) { await reader.cancel(); throw new Error('This link is larger than 8 MB. Upload a smaller document.'); }
      buffers.push(next.value);
    }
  } finally { reader.releaseLock(); }
  const result = new Uint8Array(total); let offset = 0;
  for (const buffer of buffers) { result.set(buffer,offset);offset+=buffer.length; }
  return result;
}
Deno.serve(async request => {
  const headers = {'Access-Control-Allow-Origin': request.headers.get('Origin') || '*',
    'Access-Control-Allow-Headers':'authorization, apikey, content-type', 'Access-Control-Allow-Methods':'POST, OPTIONS',
    'Content-Type':'application/json', 'Cache-Control':'no-store', 'Vary':'Origin'};
  const reply = (data: unknown, status = 200) => new Response(JSON.stringify(data),{status,headers});
  if (request.method === 'OPTIONS') return new Response(null,{status:204,headers});
  if (request.method !== 'POST') return reply({error:'Use POST.'},405);
  try {
    const authorization = request.headers.get('Authorization') || '';
    if (!authorization.startsWith('Bearer ')) return reply({error:'Sign in required.'},401);
    const base = Deno.env.get('SUPABASE_URL')!;
    const apiKey = Deno.env.get('SUPABASE_ANON_KEY')!;
    const authHeaders = {apikey:apiKey,Authorization:authorization,'Content-Type':'application/json'};
    const user = await fetch(`${base}/auth/v1/user`,{headers:authHeaders,signal:AbortSignal.timeout(10000)});
    if (!user.ok) return reply({error:'Please sign in again.'},401);
    const bodyText = await request.text();
    if (bodyText.length > 4096) return reply({error:'The link request is too large.'},413);
    const input = JSON.parse(bodyText);
    const allowed = await fetch(`${base}/rest/v1/rpc/quibly_knowledge`,{method:'POST',headers:authHeaders,
      body:JSON.stringify({p_action:'authorize_import',p_workspace_id:input.workspaceId,p_payload:{}}),signal:AbortSignal.timeout(10000)});
    if (!allowed.ok) return reply({error:'Only hosts can import links. Check that knowledge.sql has been applied.'},403);
    let url = await checkUrl(String(input.url || ''));
    const original = url.href;
    const googleDoc = url.hostname === 'docs.google.com' && url.pathname.match(/^\/document\/d\/([A-Za-z0-9_-]+)/);
    if (googleDoc) url = new URL(`https://docs.google.com/document/d/${googleDoc[1]}/export?format=txt`);
    let response: Response | null = null;
    for (let redirects = 0; redirects < 4; redirects++) {
      url = await checkUrl(url.href);
      response = await fetch(url,{redirect:'manual',headers:{Accept:'text/html,text/plain,application/pdf,application/vnd.openxmlformats-officedocument.wordprocessingml.document'},signal:AbortSignal.timeout(15000)});
      if (response.status >= 300 && response.status < 400 && response.headers.get('Location')) {
        await response.body?.cancel();url = new URL(response.headers.get('Location')!,url);response = null;continue;
      }
      break;
    }
    if (!response || !response.ok) return reply({error:'Could not read that link. It must be publicly viewable without signing in. You can upload the document instead.'},422);
    const bytes = await readLimited(response);
    const type = response.headers.get('Content-Type') || '';
    const pdf = type.includes('application/pdf') || new TextDecoder().decode(bytes.slice(0,5)) === '%PDF-';
    const docx = type.includes('wordprocessingml') || /\.docx$/i.test(url.pathname);
    if (pdf || docx) {
      let binary = '';
      for(let i=0;i<bytes.length;i+=32768) binary += String.fromCharCode(...bytes.subarray(i,i+32768));
      return reply({url:original,kind:'document',name:googleDoc ? 'Google document' : url.pathname.split('/').pop() || 'Linked document',format:pdf?'pdf':'docx',base64:btoa(binary)});
    }
    if (!type.includes('text/') && !type.includes('application/json')) return reply({error:'This link is not a readable webpage or supported document. Try uploading the file.'},422);
    let text = new TextDecoder().decode(bytes); let title = googleDoc ? 'Google document' : url.hostname;
    if (type.includes('html')) {
      const {document} = parseHTML(text);
      title = document.querySelector('title')?.textContent?.trim() || title;
      document.querySelectorAll('script,style,noscript,nav,footer,header,form,iframe').forEach(el=>el.remove());
      const main = document.querySelector('main,article,[role="main"]') || document.body;
      main.querySelectorAll('p,li,h1,h2,h3,h4,tr').forEach(el=>el.appendChild(document.createTextNode('\n\n')));
      text = main.textContent || '';
    }
    text = text.replace(/[ \t]+/g,' ').replace(/\n{3,}/g,'\n\n').trim();
    if (text.length < 20) return reply({error:'No readable text found. This may need a login or JavaScript. Paste the text or upload a document instead.'},422);
    if (text.length > 100000) return reply({error:'This page contains more than 100,000 characters. Import a smaller section as pasted text.'},422);
    return reply({url:original,title:title.slice(0,200),content:text,kind:'link'});
  } catch (error) {
    const message = error instanceof Error ? error.message : 'Could not import that link.';
    return reply({error:message.includes('abort') || message.includes('timed out') ? 'This link took too long to load. Try uploading the document instead.' : message},422);
  }
});
