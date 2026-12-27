module gent_mail.server;

import core.sync.mutex : Mutex;
import core.thread : Thread;
import std.algorithm : canFind, endsWith, startsWith;
import std.conv : to;
import std.file : exists, read, readText;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath;
import std.socket : InternetAddress, Socket, SocketOption, SocketOptionLevel, SocketShutdown, TcpSocket;
import std.string : indexOf, lineSplitter, split, strip, toLower;

import gent_mail.config : addressForHarness, GentMailConfig;
import gent_mail.dns_wizard : buildDnsPlan;
import gent_mail.email_bridge : deliverReplyViaAgentBus, mirrorEmail, trashMirroredEmail;
import gent_mail.model;
import gent_mail.report_html : escapeHtml, markdownToHtml, renderFileChipsHtml, renderLayersDetailsHtml,
    ReportMeta, writeReportToDisk;
import gent_mail.store : MailStore;
import gent_mail.typst_export : exportMessageToTypstPdf;
import gent_mail.versioninfo : gentMailVersion;

struct HttpRequest
{
    string method;
    string path;
    string query;
    string bodyText;
}

struct HttpResponse
{
    int status = 200;
    string contentType = "text/plain; charset=utf-8";
    const(ubyte)[] bodyBytes;

    static HttpResponse json(int st, JSONValue j) @safe
    {
        HttpResponse r;
        r.status = st;
        r.contentType = "application/json; charset=utf-8";
        r.bodyBytes = cast(const(ubyte)[]) j.toString();
        return r;
    }

    static HttpResponse text(int st, string contentType, string bodyStr) @safe
    {
        HttpResponse r;
        r.status = st;
        r.contentType = contentType;
        r.bodyBytes = cast(const(ubyte)[]) bodyStr;
        return r;
    }

    static HttpResponse bytes(int st, string contentType, const(ubyte)[] data) @safe
    {
        HttpResponse r;
        r.status = st;
        r.contentType = contentType;
        r.bodyBytes = data;
        return r;
    }
}

private bool isSafeReportId(string id) @safe pure nothrow
{
    if (!id.length || id.length > 96)
        return false;
    foreach (char c; id)
    {
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
            || (c >= '0' && c <= '9') || c == '-' || c == '_'))
            return false;
    }
    return true;
}

private string queryParam(string query, string key) @safe
{
    if (!query.length)
        return "";
    foreach (pair; query.split('&'))
    {
        auto eq = pair.indexOf('=');
        if (eq > 0 && pair[0 .. eq] == key)
            return urlDecode(pair[eq + 1 .. $]);
    }
    return "";
}

private string urlDecode(string s) @safe
{
    import std.array : appender;
    auto buf = appender!string;
    for (size_t i = 0; i < s.length; i++)
    {
        if (s[i] == '+')
            buf.put(' ');
        else if (s[i] == '%' && i + 2 < s.length)
        {
            int hi = hexVal(s[i + 1]);
            int lo = hexVal(s[i + 2]);
            if (hi >= 0 && lo >= 0)
            {
                buf.put(cast(char)((hi << 4) | lo));
                i += 2;
            }
            else
                buf.put(s[i]);
        }
        else
            buf.put(s[i]);
    }
    return buf.data;
}

private int hexVal(char c) @safe pure nothrow
{
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

private enum string webSvgIcon = import("gent-mail-mark.svg");

private string liveViewerHtml() @safe
{
    return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Gent Mail — Live Context-Locked Report</title>
<link rel="icon" type="image/svg+xml" href="/icon.svg">
<style>
:root {
  color-scheme: light dark;
  --bg: #ffffff; --fg: #09090b; --card: #f8fafc; --muted: #f1f5f9;
  --muted-fg: #64748b; --border: #e2e8f0; --primary: #e0249a; --radius: 10px;
}
@media (prefers-color-scheme: dark) {
  :root {
    --bg: #0b0f17; --fg: #f1f5f9; --card: #111827; --muted: #1e293b;
    --muted-fg: #94a3b8; --border: #1e293b; --primary: #f472b6;
  }
}
* { box-sizing: border-box; }
body { margin: 0; font-family: ui-sans-serif, system-ui, -apple-system, "Segoe UI", sans-serif; background: var(--bg); color: var(--fg); line-height: 1.6; }
header { position: sticky; top: 0; z-index: 10; display: flex; align-items: center; gap: 10px; padding: 12px 20px; border-bottom: 1px solid var(--border); background: var(--card); }
.pill { font-size: 11px; font-weight: 600; padding: 2px 8px; border-radius: 999px; border: 1px solid var(--border); color: var(--primary); background: var(--bg); }
.spacer { flex: 1; }
button, a.btn { padding: 6px 11px; font-size: 12px; font-weight: 500; border-radius: 8px; border: 1px solid var(--border); background: var(--bg); color: var(--fg); text-decoration: none; cursor: pointer; }
main { max-width: 920px; margin: 0 auto; padding: 24px 20px 64px; }
.meta { background: var(--card); border: 1px solid var(--border); border-radius: var(--radius); padding: 16px 18px; margin-bottom: 18px; }
.chip-row { display: flex; flex-wrap: wrap; gap: 6px; margin: 10px 0; }
.file-chip { display: inline-flex; align-items: center; gap: 6px; padding: 3px 8px; border-radius: 7px; font-size: 12px; border: 1px solid var(--border); background: var(--card); font-family: ui-monospace, Menlo, Consolas, monospace; }
.diff-add { color: #16a34a; font-weight: 600; }
.diff-del { color: #dc2626; font-weight: 600; }
details.layer-box { margin: 12px 0; border: 1px solid var(--border); border-radius: var(--radius); background: var(--card); padding: 10px 14px; }
details.layer-box summary { cursor: pointer; font-size: 13px; }
.layer-detail { font-size: 12px; color: var(--muted-fg); }
iframe.rpt { width: 100%; min-height: 520px; border: 1px solid var(--border); border-radius: var(--radius); background: var(--bg); margin-top: 14px; }
</style>
</head>
<body>
<header>
  <img src="/icon.svg" alt="" width="20" height="20">
  <strong>Context-Locked Report</strong>
  <span class="pill" id="lockPill">Synced</span>
  <div class="spacer"></div>
  <button type="button" id="pdfBtn">Compile Typst PDF</button>
  <a class="btn" href="/">Open Inbox</a>
</header>
<main id="view"><div class="meta">Select any topic or message inside Gent Mail to follow it live here.</div></main>
<script>
(function(){
  let lastStamp = '';
  let activeMsgId = '';
  function esc(s){ return String(s||'').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c])); }
  function chipIcon(k){ return k==='md'?'M↓':(k==='json'?'{}':(k==='code'?'<>':'▪')); }
  async function poll(){
    try {
      const sRes = await fetch('/api/selection');
      const sel = await sRes.json();
      const stamp = (sel.updatedAt||'') + '|' + (sel.messageId||'') + '|' + (sel.topicId||'');
      if (!sel.messageId || stamp === lastStamp) return;
      lastStamp = stamp;
      activeMsgId = sel.messageId;
      const mRes = await fetch('/api/messages/' + encodeURIComponent(sel.messageId));
      if (!mRes.ok) return;
      const m = await mRes.json();
      const chips = (m.fileChips||[]).map(c =>
        '<span class="file-chip"><strong>'+esc(chipIcon(c.kind))+'</strong> '+esc(c.label||c.path)+
        (c.added>0?' <span class="diff-add">+'+c.added+'</span>':'')+
        (c.removed>0?' <span class="diff-del">-'+c.removed+'</span>':'')+'</span>'
      ).join('');
      const act = (m.activityLog||[]).length ?
        '<details class="layer-box"><summary><strong>Activity Log</strong> ('+m.activityLog.length+')</summary><ul>'+
        m.activityLog.map(a=>'<li><strong>'+esc(a.kind)+'</strong> '+esc(a.label)+(a.durationMs>0?' ['+(a.durationMs/1000).toFixed(1)+'s]':'')+(a.detail?'<div class="layer-detail">'+esc(a.detail)+'</div>':'')+'</li>').join('')+
        '</ul></details>' : '';
      const end = (m.endingBoilerplate||[]).length ?
        '<details class="layer-box"><summary><strong>Ending Boilerplate</strong> ('+m.endingBoilerplate.length+')</summary><ul>'+
        m.endingBoilerplate.map(b=>'<li>✓ '+esc(b.label)+'</li>').join('')+
        '</ul></details>' : '';
      const frame = m.reportId ? '<iframe class="rpt" src="/reports/'+esc(m.reportId)+'.html"></iframe>' : '';
      document.getElementById('view').innerHTML =
        '<div class="meta"><h1>'+esc(m.subject)+'</h1>'+
        '<div style="font-size:12px;color:var(--muted-fg)">From: '+esc(m.fromAddr)+' &middot; Bucket: '+esc(m.sourceConversationId)+' &middot; Topic: '+esc(m.topicId)+'</div>'+
        (chips?'<div class="chip-row">'+chips+'</div>':'')+'</div>'+
        '<article>'+(m.greeting?'<p>'+esc(m.greeting)+'</p>':'')+
        '<p>'+esc(m.bodyMarkdown||m.bodyText||m.summary).replace(/\n\n/g,'</p><p>').replace(/\n/g,'<br>')+'</p>'+
        (m.signature?'<p><em>'+esc(m.signature)+'</em></p>':'')+'</article>'+
        act + end + frame;
    } catch (_) {}
  }
  document.getElementById('pdfBtn').onclick = async () => {
    if (!activeMsgId) return;
    const r = await fetch('/api/messages/' + encodeURIComponent(activeMsgId) + '/typst-pdf', { method: 'POST' });
    const j = await r.json();
    if (j.ok && j.url) window.open(j.url, '_blank');
    else alert(j.detail || 'Typst compile failed');
  };
  poll();
  setInterval(poll, 1200);
})();
</script>
</body>
</html>`;
}

private string webAppHtml(const ref GentMailConfig cfg) @safe
{
    return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Gent Mail</title>
<link rel="icon" type="image/svg+xml" href="/icon.svg">
<style>
:root {
  color-scheme: light dark;
  --bg: #ffffff; --fg: #09090b; --panel: #f8fafc; --muted: #f1f5f9;
  --muted-fg: #64748b; --border: #e2e8f0; --primary: #e0249a;
  --primary-soft: rgba(224, 36, 154, 0.12); --danger: #dc2626; --radius: 10px;
}
@media (prefers-color-scheme: dark) {
  :root:not([data-theme="light"]) {
    --bg: #0b0f17; --fg: #f1f5f9; --panel: #111827; --muted: #1e293b;
    --muted-fg: #94a3b8; --border: #1e293b; --primary: #f472b6;
    --primary-soft: rgba(244, 114, 182, 0.16); --danger: #f87171;
  }
}
:root[data-theme="dark"] {
  --bg: #0b0f17; --fg: #f1f5f9; --panel: #111827; --muted: #1e293b;
  --muted-fg: #94a3b8; --border: #1e293b; --primary: #f472b6;
  --primary-soft: rgba(244, 114, 182, 0.16); --danger: #f87171;
}
* { box-sizing: border-box; }
html, body { height: 100%; margin: 0; font-family: ui-sans-serif, system-ui, -apple-system, "Segoe UI", sans-serif; background: var(--bg); color: var(--fg); }
.app { display: flex; flex-direction: column; height: 100vh; }
header.bar { height: 48px; padding: 0 14px; border-bottom: 1px solid var(--border); display: flex; align-items: center; gap: 10px; background: var(--panel); }
header.bar .title { font-weight: 600; font-size: 14px; }
header.bar .pill { font-size: 11px; padding: 2px 8px; border-radius: 999px; background: var(--primary-soft); color: var(--primary); font-weight: 600; }
header.bar .spacer { flex: 1; }
header.bar input { width: 220px; padding: 5px 10px; border-radius: 8px; border: 1px solid var(--border); background: var(--bg); color: var(--fg); font-size: 13px; }
button, .btn { padding: 6px 11px; font-size: 12px; font-weight: 500; border-radius: 8px; border: 1px solid var(--border); background: var(--bg); color: var(--fg); cursor: pointer; text-decoration: none; display: inline-flex; align-items: center; gap: 6px; }
button.primary { background: var(--primary); color: #fff; border-color: var(--primary); }
button.theme { width: 32px; height: 32px; justify-content: center; padding: 0; }
.panes { flex: 1; display: grid; grid-template-columns: 240px 340px 1fr; min-height: 0; }
.pane { min-width: 0; min-height: 0; overflow-y: auto; border-right: 1px solid var(--border); display: flex; flex-direction: column; }
.pane:last-child { border-right: none; }
.nav-sec { padding: 12px; }
.nav-sec h4 { margin: 12px 6px 6px; font-size: 11px; text-transform: uppercase; letter-spacing: 0.05em; color: var(--muted-fg); }
.nav-item { display: flex; align-items: center; justify-content: space-between; width: 100%; border: none; background: transparent; padding: 7px 10px; border-radius: 8px; text-align: left; font-size: 13px; color: var(--fg); }
.nav-item.active, .nav-item:hover { background: var(--muted); }
.persona-dot { display: inline-block; width: 9px; height: 9px; border-radius: 999px; margin-right: 7px; }
.topic-card { margin: 8px; padding: 12px; border-radius: 10px; border: 1px solid var(--border); background: var(--panel); cursor: grab; transition: border-color .12s; }
.topic-card.active { border-color: var(--primary); background: var(--muted); }
.topic-card.drop-over { border: 2px dashed var(--primary); }
.topic-icon { width: 32px; height: 32px; border-radius: 8px; display: inline-flex; align-items: center; justify-content: center; color: #fff; font-weight: 700; font-size: 13px; margin: 6px 0; }
.topic-title { font-size: 13px; font-weight: 600; }
.topic-sum { font-size: 12px; color: var(--muted-fg); margin-top: 4px; }
.drop-zone { padding: 10px; border: 2px dashed var(--border); border-radius: 9px; background: var(--panel); font-size: 12px; color: var(--muted-fg); display: flex; flex-wrap: wrap; gap: 6px; }
.drop-zone.drop-over { border-color: var(--primary); color: var(--fg); }
.ref-chip { display: inline-flex; align-items: center; gap: 6px; padding: 3px 8px; border-radius: 999px; font-size: 11px; background: var(--primary-soft); color: var(--primary); }
.file-chip { display: inline-flex; align-items: center; gap: 6px; padding: 3px 8px; border-radius: 7px; font-size: 12px; border: 1px solid var(--border); background: var(--panel); font-family: ui-monospace, Menlo, Consolas, monospace; }
.diff-add { color: #16a34a; font-weight: 600; }
.diff-del { color: #dc2626; font-weight: 600; }
details.layer-box { margin: 12px 0; border: 1px solid var(--border); border-radius: 9px; background: var(--panel); padding: 10px 12px; }
details.layer-box summary { cursor: pointer; font-size: 13px; }
.reader-pad { padding: 16px 20px; }
.empty { padding: 24px; color: var(--muted-fg); font-size: 13px; }
</style>
</head>
<body>
<div class="app">
  <header class="bar">
    <img src="/icon.svg" alt="Gent Mail" width="22" height="22">
    <span class="title">Gent Mail</span>
    <span class="pill">v` ~ gentMailVersion ~ `</span>
    <div class="spacer"></div>
    <input id="searchBox" type="search" placeholder="Search topics...">
    <button type="button" class="primary" id="newEmailBtn">+ New Email</button>
    <a class="btn" target="_blank" href="/viewer/live">Locked Report</a>
    <button class="theme" type="button" id="themeToggle" title="Toggle light/dark theme">&#9680;</button>
  </header>
  <div class="panes">
    <aside class="pane">
      <div class="nav-sec">
        <h4>Mailboxes</h4>
        <button class="nav-item active" data-filter="needs_followup"><span>Follow-ups</span><span id="cntFollow">0</span></button>
        <button class="nav-item" data-filter=""><span>All topics</span><span id="cntAll">0</span></button>
        <button class="nav-item" data-filter="replied"><span>Replied</span><span id="cntRep">0</span></button>
        <button class="nav-item" data-filter="invalidated"><span>Invalidated</span><span id="cntInv">0</span></button>
        <h4>Source Conversations</h4>
        <div id="convNav"></div>
      </div>
    </aside>
    <section class="pane" id="listPane"><div class="empty">Loading topics...</div></section>
    <main class="pane" id="readerPane"><div class="empty">Pick a topic mail-piece card to read, drag cards together to merge, or drag cards into + New Email as references.</div></main>
  </div>
</div>
<script>
(function(){
  const btn = document.getElementById('themeToggle');
  const mq = window.matchMedia('(prefers-color-scheme: dark)');
  let manual = null;
  function applyTheme(){ if (manual) document.documentElement.setAttribute('data-theme', manual); else document.documentElement.removeAttribute('data-theme'); }
  btn.onclick = () => { manual = (manual ? manual === 'dark' : mq.matches) ? 'light' : 'dark'; applyTheme(); };

  let statusFilter = '', convFilter = '', selectedTopicId = '', composing = false;
  let topics = [], convs = [], refTopics = [];
  function esc(s){ return String(s||'').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c])); }
  function chipIcon(k){ return k==='md'?'M↓':(k==='json'?'{}':(k==='code'?'<>':'▪')); }

  async function loadAll(){
    const q = encodeURIComponent(document.getElementById('searchBox').value || '');
    const [tRes, cRes, hRes] = await Promise.all([
      fetch('/api/topics?sourceConversationId='+encodeURIComponent(convFilter)+'&status='+encodeURIComponent(statusFilter)+'&q='+q),
      fetch('/api/conversations'),
      fetch('/api/health')
    ]);
    topics = (await tRes.json()).topics || [];
    convs = (await cRes.json()).conversations || [];
    const h = await hRes.json();
    document.getElementById('cntFollow').textContent = h.needsFollowup ?? 0;
    document.getElementById('cntAll').textContent = h.topicCount ?? 0;
    document.getElementById('cntRep').textContent = h.replied ?? 0;
    document.getElementById('cntInv').textContent = h.invalidated ?? 0;
    const cn = document.getElementById('convNav');
    cn.innerHTML = convs.map(c =>
      '<button class="nav-item'+(convFilter===c.id?' active':'')+'" data-cid="'+esc(c.id)+'">'+
      '<span><span class="persona-dot" style="background:'+esc(c.personaAccent||'#e0249a')+'"></span>'+esc(c.personaName||c.title)+'</span>'+
      '<span>'+c.topicCount+'</span></button>'
    ).join('');
    cn.querySelectorAll('button').forEach(el => {
      el.onclick = () => { convFilter = convFilter === el.dataset.cid ? '' : el.dataset.cid; loadAll(); };
    });
    renderTopics();
    if (!composing) {
      if (topics.length && !topics.find(x => x.id === selectedTopicId)) selectedTopicId = topics[0].id;
      await renderReader();
    } else renderComposer();
  }

  function renderTopics(){
    const pane = document.getElementById('listPane');
    if (!topics.length) { pane.innerHTML = '<div class="empty">No topic threads match.</div>'; return; }
    pane.innerHTML = topics.map(t =>
      '<div class="topic-card'+(t.id===selectedTopicId&&!composing?' active':'')+'" draggable="true" data-tid="'+esc(t.id)+'">'+
      '<div class="topic-title">'+esc(t.title)+'</div>'+
      (t.cardImagePath?'':'<div class="topic-icon" style="background:'+esc(t.fallbackTint||'#3b82f6')+'">'+esc((t.fallbackIcon||'T').slice(0,2).toUpperCase())+'</div>')+
      '<div class="topic-sum">'+esc(t.previewSummary||'No summary yet')+'</div>'+
      '<div style="font-size:11px;color:var(--muted-fg);margin-top:6px">'+t.messageCount+' msg(s) &middot; '+esc(t.status)+'</div></div>'
    ).join('');
    pane.querySelectorAll('.topic-card').forEach(el => {
      const tid = el.dataset.tid;
      el.onclick = () => { composing = false; selectedTopicId = tid; loadAll(); };
      el.ondragstart = e => e.dataTransfer.setData('text/topic-id', tid);
      el.ondragover = e => { e.preventDefault(); el.classList.add('drop-over'); };
      el.ondragleave = () => el.classList.remove('drop-over');
      el.ondrop = async e => {
        e.preventDefault(); el.classList.remove('drop-over');
        const fromId = e.dataTransfer.getData('text/topic-id');
        if (fromId && fromId !== tid) {
          await fetch('/api/topics/merge', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({fromTopicId:fromId, intoTopicId:tid}) });
          selectedTopicId = tid; loadAll();
        }
      };
    });
  }

  function renderComposer(){
    const pane = document.getElementById('readerPane');
    const chips = refTopics.map(id => {
      const t = topics.find(x => x.id === id);
      return '<span class="ref-chip">'+esc(t?t.title:id)+' <a href="#" data-rm="'+esc(id)+'">&times;</a></span>';
    }).join('');
    pane.innerHTML = '<div class="reader-pad"><h2>New Email</h2>'+
      '<div id="refDrop" class="drop-zone">'+(chips||'Drag topic cards here to reference them together...')+'</div>'+
      '<p><input id="compSubj" placeholder="Subject / new topic title" style="width:100%;padding:8px;border-radius:8px;border:1px solid var(--border);background:var(--bg);color:var(--fg)"></p>'+
      '<p><textarea id="compBody" rows="8" placeholder="Write your message..." style="width:100%;padding:8px;border-radius:8px;border:1px solid var(--border);background:var(--bg);color:var(--fg)"></textarea></p>'+
      '<button type="button" class="primary" id="compSend">Send</button> <button type="button" id="compCancel">Cancel</button></div>';
    const dz = document.getElementById('refDrop');
    dz.ondragover = e => { e.preventDefault(); dz.classList.add('drop-over'); };
    dz.ondragleave = () => dz.classList.remove('drop-over');
    dz.ondrop = e => {
      e.preventDefault(); dz.classList.remove('drop-over');
      const tid = e.dataTransfer.getData('text/topic-id');
      if (tid && !refTopics.includes(tid)) { refTopics.push(tid); renderComposer(); }
    };
    pane.querySelectorAll('[data-rm]').forEach(a => a.onclick = e => { e.preventDefault(); refTopics = refTopics.filter(x => x !== a.dataset.rm); renderComposer(); });
    document.getElementById('compCancel').onclick = () => { composing = false; renderReader(); };
    document.getElementById('compSend').onclick = async () => {
      const subject = document.getElementById('compSubj').value.trim();
      const body = document.getElementById('compBody').value.trim();
      if (!subject) return;
      await fetch('/api/compose', { method:'POST', headers:{'Content-Type':'application/json'},
        body:JSON.stringify({sourceConversationId: convFilter || (convs[0]?.id||'conv-general'), subject, body, referencedTopicIds: refTopics}) });
      refTopics = []; composing = false; loadAll();
    };
  }

  async function renderReader(){
    const pane = document.getElementById('readerPane');
    if (!selectedTopicId) { pane.innerHTML = '<div class="empty">Select a topic card.</div>'; return; }
    const res = await fetch('/api/topics/'+encodeURIComponent(selectedTopicId)+'/messages');
    const msgs = (await res.json()).messages || [];
    if (!msgs.length) { pane.innerHTML = '<div class="empty">No messages in this topic.</div>'; return; }
    const latest = msgs[msgs.length-1];
    fetch('/api/selection', { method:'POST', headers:{'Content-Type':'application/json'},
      body:JSON.stringify({sourceConversationId:latest.sourceConversationId, topicId:selectedTopicId, messageId:latest.id}) });
    const chips = (latest.fileChips||[]).map(c =>
      '<span class="file-chip"><strong>'+esc(chipIcon(c.kind))+'</strong> '+esc(c.label||c.path)+
      (c.added>0?' <span class="diff-add">+'+c.added+'</span>':'')+
      (c.removed>0?' <span class="diff-del">-'+c.removed+'</span>':'')+'</span>'
    ).join('');
    const act = (latest.activityLog||[]).length ?
      '<details class="layer-box"><summary><strong>Activity Log</strong> ('+latest.activityLog.length+' step(s))</summary><ul>'+
      latest.activityLog.map(a=>'<li><strong>'+esc(a.kind)+'</strong> '+esc(a.label)+(a.durationMs>0?' ['+(a.durationMs/1000).toFixed(1)+'s]':'')+'</li>').join('')+
      '</ul></details>' : '';
    const end = (latest.endingBoilerplate||[]).length ?
      '<details class="layer-box"><summary><strong>Ending Boilerplate</strong> ('+latest.endingBoilerplate.length+' check(s))</summary><ul>'+
      latest.endingBoilerplate.map(b=>'<li>✓ '+esc(b.label)+'</li>').join('')+
      '</ul></details>' : '';
    pane.innerHTML = '<div class="reader-pad"><h2>'+esc(latest.subject)+'</h2>'+
      '<div style="font-size:12px;color:var(--muted-fg);margin-bottom:8px">From: '+esc(latest.fromAddr)+' &middot; Bucket: '+esc(latest.sourceConversationId)+'</div>'+
      (chips?'<div style="display:flex;flex-wrap:wrap;gap:6px;margin-bottom:12px">'+chips+'</div>':'')+
      '<div style="margin-bottom:14px">'+(latest.greeting?'<p>'+esc(latest.greeting)+'</p>':'')+
      '<p>'+esc(latest.bodyMarkdown||latest.bodyText||latest.summary).replace(/\n\n/g,'</p><p>').replace(/\n/g,'<br>')+'</p>'+
      (latest.signature?'<p><em>'+esc(latest.signature)+'</em></p>':'')+'</div>'+
      act + end +
      '<div style="display:flex;gap:8px;margin-top:14px"><a class="btn" target="_blank" href="/viewer/live">Locked Report</a>'+
      '<button type="button" id="pdfBtn">Typst PDF</button></div></div>';
    document.getElementById('pdfBtn').onclick = async () => {
      const r = await fetch('/api/messages/'+encodeURIComponent(latest.id)+'/typst-pdf', {method:'POST'});
      const j = await r.json();
      if (j.ok && j.url) window.open(j.url, '_blank');
    };
  }

  document.getElementById('newEmailBtn').onclick = () => { composing = true; renderComposer(); };
  document.querySelectorAll('.nav-item[data-filter]').forEach(b => {
    b.onclick = () => {
      document.querySelectorAll('.nav-item[data-filter]').forEach(x => x.classList.remove('active'));
      b.classList.add('active'); statusFilter = b.dataset.filter; loadAll();
    };
  });
  document.getElementById('searchBox').addEventListener('input', loadAll);

  // WebMCP baseline (agent-operable-web-ui)
  if (document.modelContext && typeof document.modelContext.registerTool === 'function') {
    document.modelContext.registerTool({
      name: 'gent_mail_list_topics',
      description: 'List topic threads inside Gent Mail.',
      inputSchema: { type: 'object', properties: { sourceConversationId: { type: 'string' } } },
      execute: async (args) => (await fetch('/api/topics?sourceConversationId='+encodeURIComponent(args?.sourceConversationId||''))).json()
    });
    document.modelContext.registerTool({
      name: 'gent_mail_merge_topics',
      description: 'Merge one topic thread into another.',
      inputSchema: { type: 'object', properties: { fromTopicId: { type: 'string' }, intoTopicId: { type: 'string' } }, required: ['fromTopicId','intoTopicId'] },
      execute: async (args) => {
        const r = await fetch('/api/topics/merge', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify(args) });
        await loadAll(); return r.json();
      }
    });
    document.modelContext.registerTool({
      name: 'gent_mail_compose',
      description: 'Compose a new topic email referencing existing topics.',
      inputSchema: { type: 'object', properties: { sourceConversationId: { type: 'string' }, subject: { type: 'string' }, body: { type: 'string' }, referencedTopicIds: { type: 'array', items: { type: 'string' } } }, required: ['subject'] },
      execute: async (args) => {
        const r = await fetch('/api/compose', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify(args) });
        await loadAll(); return r.json();
      }
    });
  }

  loadAll();
})();
</script>
</body>
</html>`;
}

HttpResponse dispatchRequest(ref GentMailConfig cfg, MailStore store, string dataDir,
    const ref HttpRequest req, Mutex storeMtx = null) @trusted
{
    if (storeMtx !is null)
        storeMtx.lock();
    scope (exit)
    {
        if (storeMtx !is null)
            storeMtx.unlock();
    }

    if (req.method == "GET" && (req.path == "/" || req.path == "/index.html"))
        return HttpResponse.text(200, "text/html; charset=utf-8", webAppHtml(cfg));

    if (req.method == "GET" && req.path == "/viewer/live")
        return HttpResponse.text(200, "text/html; charset=utf-8", liveViewerHtml());

    if (req.method == "GET" && req.path == "/icon.svg")
        return HttpResponse.text(200, "image/svg+xml", webSvgIcon);

    if (req.method == "GET" && req.path.startsWith("/reports/") && req.path.endsWith(".html"))
    {
        auto id = req.path["/reports/".length .. $ - ".html".length];
        if (!isSafeReportId(id))
            return HttpResponse.text(400, "text/plain; charset=utf-8", "Invalid report id");
        auto filePath = buildPath(dataDir, "reports", id ~ ".html");
        if (!exists(filePath))
            return HttpResponse.text(404, "text/plain; charset=utf-8", "Report not found");
        return HttpResponse.text(200, "text/html; charset=utf-8", readText(filePath));
    }

    if (req.method == "GET" && req.path.startsWith("/reports/") && req.path.endsWith(".pdf"))
    {
        auto id = req.path["/reports/".length .. $ - ".pdf".length];
        if (!isSafeReportId(id))
            return HttpResponse.text(400, "text/plain; charset=utf-8", "Invalid report id");
        auto filePath = buildPath(dataDir, "reports", id ~ ".pdf");
        if (!exists(filePath))
            return HttpResponse.text(404, "text/plain; charset=utf-8", "PDF report not found");
        return HttpResponse.bytes(200, "application/pdf", cast(const(ubyte)[]) read(filePath));
    }

    if (req.method == "GET" && req.path == "/api/health")
    {
        auto c = store.counts();
        JSONValue j = countsToJson(c);
        j["ok"] = true;
        j["version"] = gentMailVersion;
        j["port"] = cast(int) cfg.listenPort;
        j["domain"] = cfg.domain;
        return HttpResponse.json(200, j);
    }

    if (req.method == "GET" && req.path == "/api/selection")
    {
        auto sel = store.getActiveSelection();
        JSONValue j = JSONValue.emptyObject;
        j["sourceConversationId"] = sel.sourceConversationId;
        j["topicId"] = sel.topicId;
        j["messageId"] = sel.messageId;
        j["updatedAt"] = sel.updatedAt;
        return HttpResponse.json(200, j);
    }

    if (req.method == "POST" && req.path == "/api/selection")
    {
        try
        {
            auto body = parseJSON(req.bodyText);
            string sc = "sourceConversationId" in body ? body["sourceConversationId"].str : "";
            string tid = "topicId" in body ? body["topicId"].str : "";
            string mid = "messageId" in body ? body["messageId"].str : "";
            store.setActiveSelection(sc, tid, mid);
            JSONValue j = JSONValue.emptyObject;
            j["ok"] = true;
            return HttpResponse.json(200, j);
        }
        catch (Exception exc)
        {
            return HttpResponse.text(400, "text/plain; charset=utf-8", exc.msg);
        }
    }

    if (req.method == "GET" && req.path == "/api/conversations")
    {
        JSONValue[] arr;
        foreach (sc; store.listSourceConversations())
            arr ~= sourceConversationToJson(sc);
        JSONValue j = JSONValue.emptyObject;
        j["conversations"] = JSONValue(arr);
        return HttpResponse.json(200, j);
    }

    if (req.method == "POST" && req.path.startsWith("/api/conversations/") && req.path.endsWith("/persona"))
    {
        auto cid = urlDecode(req.path["/api/conversations/".length .. $ - "/persona".length]);
        try
        {
            auto body = req.bodyText.strip.length ? parseJSON(req.bodyText) : JSONValue.emptyObject;
            if ("randomize" in body && body["randomize"].type == JSONType.true_)
            {
                auto updated = store.randomizePersona(cid);
                return HttpResponse.json(200, sourceConversationToJson(updated));
            }
            store.ensureSourceConversation(cid, "agy");
            store.updatePersona(
                cid,
                "name" in body ? body["name"].str : "Persona",
                "archetype" in body ? body["archetype"].str : "",
                "icon" in body ? body["icon"].str : "sparkles",
                "accent" in body ? body["accent"].str : "#E0249A",
                "tagline" in body ? body["tagline"].str : "",
                "tonePrompt" in body ? body["tonePrompt"].str : "",
                "title" in body ? body["title"].str : "",
            );
            SourceConversation updated;
            store.getSourceConversation(cid, updated);
            return HttpResponse.json(200, sourceConversationToJson(updated));
        }
        catch (Exception exc)
        {
            return HttpResponse.text(400, "text/plain; charset=utf-8", exc.msg);
        }
    }

    if (req.method == "GET" && req.path == "/api/topics")
    {
        auto sc = queryParam(req.query, "sourceConversationId");
        auto st = queryParam(req.query, "status");
        auto hr = queryParam(req.query, "harness");
        auto q = queryParam(req.query, "q");
        JSONValue[] arr;
        foreach (t; store.listTopics(sc, st, hr, q))
            arr ~= topicToJson(t);
        JSONValue j = JSONValue.emptyObject;
        j["topics"] = JSONValue(arr);
        return HttpResponse.json(200, j);
    }

    if (req.method == "POST" && req.path == "/api/topics/merge")
    {
        try
        {
            auto body = parseJSON(req.bodyText);
            auto fromId = "fromTopicId" in body ? body["fromTopicId"].str : "";
            auto intoId = "intoTopicId" in body ? body["intoTopicId"].str : "";
            bool ok = store.mergeTopics(fromId, intoId);
            JSONValue j = JSONValue.emptyObject;
            j["ok"] = ok;
            return HttpResponse.json(ok ? 200 : 400, j);
        }
        catch (Exception exc)
        {
            return HttpResponse.text(400, "text/plain; charset=utf-8", exc.msg);
        }
    }

    if (req.method == "GET" && req.path.startsWith("/api/topics/") && req.path.endsWith("/messages"))
    {
        auto tid = urlDecode(req.path["/api/topics/".length .. $ - "/messages".length]);
        JSONValue[] arr;
        foreach (m; store.listTopicMessages(tid))
            arr ~= messageToJson(m);
        JSONValue j = JSONValue.emptyObject;
        j["messages"] = JSONValue(arr);
        return HttpResponse.json(200, j);
    }

    if (req.method == "POST" && req.path == "/api/compose")
    {
        try
        {
            auto body = parseJSON(req.bodyText);
            MailMessage m;
            m.senderRole = "user";
            m.harness = "harness" in body ? normalizeHarnessId(body["harness"].str) : "agy";
            m.sourceConversationId = "sourceConversationId" in body ? body["sourceConversationId"].str : "conv-general";
            m.conversationId = m.sourceConversationId;
            m.subject = "subject" in body ? body["subject"].str : "New topic";
            m.bodyText = "body" in body ? body["body"].str : "";
            m.bodyMarkdown = m.bodyText;
            m.summary = m.bodyText.length > 140 ? m.bodyText[0 .. 140] : m.bodyText;
            m.fromAddr = cfg.destinationEmail.length ? cfg.destinationEmail : ("user@" ~ cfg.domain);
            m.toAddr = addressForHarness(cfg, m.harness);
            m.status = MessageStatus.open;
            if ("referencedTopicIds" in body && body["referencedTopicIds"].type == JSONType.array)
                foreach (ref el; body["referencedTopicIds"].array)
                    if (el.type == JSONType.string && el.str.length)
                        m.referencedTopicIds ~= el.str;
            m = store.insertMessage(m, m.subject);
            return HttpResponse.json(201, messageToJson(m));
        }
        catch (Exception exc)
        {
            return HttpResponse.text(400, "text/plain; charset=utf-8", exc.msg);
        }
    }

    if (req.method == "GET" && req.path == "/api/harnesses")
    {
        JSONValue[] arr;
        foreach (h; store.listHarnesses())
            arr ~= harnessToJson(h);
        JSONValue j = JSONValue.emptyObject;
        j["harnesses"] = JSONValue(arr);
        return HttpResponse.json(200, j);
    }

    if (req.method == "GET" && req.path == "/api/dns/plan")
    {
        auto plan = buildDnsPlan(cfg.domain, cfg.destinationEmail, cfg.dnsProvider, cfg.harnesses);
        return HttpResponse.json(200, dnsPlanToJson(plan));
    }

    if (req.method == "GET" && req.path == "/api/messages")
    {
        MailFilter f;
        f.status = queryParam(req.query, "status");
        f.harness = queryParam(req.query, "harness");
        f.sourceConversationId = queryParam(req.query, "sourceConversationId");
        f.topicId = queryParam(req.query, "topicId");
        f.search = queryParam(req.query, "q");
        JSONValue[] arr;
        foreach (m; store.listMessages(f))
            arr ~= messageToJson(m);
        JSONValue j = JSONValue.emptyObject;
        j["messages"] = JSONValue(arr);
        return HttpResponse.json(200, j);
    }

    if (req.method == "POST" && req.path == "/api/messages")
    {
        try
        {
            auto body = parseJSON(req.bodyText);
            MailMessage m;
            m.harness = "harness" in body ? normalizeHarnessId(body["harness"].str) : "agy";
            m.conversationId = "conversationId" in body ? body["conversationId"].str : "";
            m.sourceConversationId = "sourceConversationId" in body ? body["sourceConversationId"].str : m.conversationId;
            m.topicId = "topicId" in body ? body["topicId"].str : "";
            m.fromAddr = "fromAddr" in body && body["fromAddr"].str.length
                ? body["fromAddr"].str : addressForHarness(cfg, m.harness);
            m.toAddr = cfg.destinationEmail;
            m.subject = "subject" in body ? body["subject"].str : "Follow-up";
            m.summary = "summary" in body ? body["summary"].str : "";
            m.bodyText = "body" in body ? body["body"].str : m.summary;
            m.deeplink = "deeplink" in body ? body["deeplink"].str : "";
            m.needsFollowup = "needsFollowup" in body && body["needsFollowup"].type == JSONType.true_;
            m.status = m.needsFollowup ? MessageStatus.needsFollowup : MessageStatus.open;

            if ("layers" in body)
                applyLayersJson(m, body["layers"].toString());

            if ("reportMd" in body && body["reportMd"].str.length)
            {
                ReportMeta meta;
                meta.title = m.subject;
                meta.harness = m.harness;
                meta.conversationId = m.conversationId;
                meta.deeplink = m.deeplink;
                meta.status = m.status;
                auto rpt = writeReportToDisk(dataDir, cfg.listenHost, cfg.listenPort, meta, body["reportMd"].str, false);
                m.reportId = rpt.id;
                m.reportPath = rpt.diskPath;
                m.reportUrl = rpt.httpUrl;
                store.insertReport(rpt.id, m.subject, m.harness, m.conversationId, m.deeplink, rpt.diskPath, rpt.httpUrl);
            }
            string topicTitle = "topicTitle" in body ? body["topicTitle"].str : "";
            string cardImage = "cardImagePath" in body ? body["cardImagePath"].str : "";
            m = store.insertMessage(m, topicTitle, cardImage);
            bool dryRun = ("dryRun" in body && body["dryRun"].type == JSONType.true_);
            bool skipEmail = ("noEmail" in body && body["noEmail"].type == JSONType.true_);
            if (!skipEmail)
                mirrorEmail(cfg, m, dryRun);
            return HttpResponse.json(201, messageToJson(m));
        }
        catch (Exception exc)
        {
            JSONValue err = JSONValue.emptyObject;
            err["ok"] = false;
            err["error"] = exc.msg;
            return HttpResponse.json(400, err);
        }
    }

    if (req.method == "POST" && req.path.startsWith("/api/messages/") && req.path.endsWith("/typst-pdf"))
    {
        auto id = req.path["/api/messages/".length .. $ - "/typst-pdf".length];
        MailMessage m;
        if (!store.getMessage(id, m))
            return HttpResponse.text(404, "text/plain; charset=utf-8", "Message not found");
        TopicThread t;
        store.getTopic(m.topicId, t);
        SourceConversation sc;
        store.getSourceConversation(m.sourceConversationId, sc);
        auto res = exportMessageToTypstPdf(dataDir, m, t, sc);
        if (res.ok)
            store.updateTypstPdfPath(m.id, res.pdfPath);
        JSONValue j = JSONValue.emptyObject;
        j["ok"] = res.ok;
        j["typPath"] = res.typPath;
        j["pdfPath"] = res.pdfPath;
        j["detail"] = res.detail;
        auto baseId = m.reportId.length ? m.reportId : m.id;
        j["url"] = format("http://%s:%d/reports/%s.pdf", cfg.listenHost, cfg.listenPort, baseId);
        return HttpResponse.json(res.ok ? 200 : 500, j);
    }

    if (req.method == "POST" && req.path.startsWith("/api/messages/") && req.path.endsWith("/reply"))
    {
        auto id = req.path["/api/messages/".length .. $ - "/reply".length];
        MailMessage parent;
        if (!store.getMessage(id, parent))
            return HttpResponse.text(404, "text/plain; charset=utf-8", "Message not found");
        try
        {
            auto body = parseJSON(req.bodyText);
            auto replyText = "text" in body ? body["text"].str : "";
            bool dryRun = ("dryRun" in body && body["dryRun"].type == JSONType.true_);
            auto res = deliverReplyViaAgentBus(cfg, parent, replyText, dryRun);
            store.recordReply(id, replyText, res.ok && !dryRun);
            JSONValue outJ = JSONValue.emptyObject;
            outJ["ok"] = res.ok;
            outJ["dryRun"] = dryRun;
            outJ["detail"] = res.detail;
            return HttpResponse.json(200, outJ);
        }
        catch (Exception exc)
        {
            return HttpResponse.text(400, "text/plain; charset=utf-8", exc.msg);
        }
    }

    if (req.method == "POST" && req.path.startsWith("/api/conversations/") && req.path.endsWith("/invalidate"))
    {
        auto cid = urlDecode(req.path["/api/conversations/".length .. $ - "/invalidate".length]);
        string reason = "Invalidated";
        bool deleteEmail = false;
        bool dryRun = false;
        try
        {
            if (req.bodyText.strip.length)
            {
                auto body = parseJSON(req.bodyText);
                if ("reason" in body && body["reason"].type == JSONType.string)
                    reason = body["reason"].str;
                if ("deleteEmail" in body && body["deleteEmail"].type == JSONType.true_)
                    deleteEmail = true;
                if ("dryRun" in body && body["dryRun"].type == JSONType.true_)
                    dryRun = true;
            }
        }
        catch (Exception) {}
        auto affected = store.invalidateConversation(cid, reason);
        int trashed = 0;
        if (deleteEmail)
        {
            foreach (ref m; affected)
            {
                auto tr = trashMirroredEmail(cfg, m, dryRun);
                if (tr.ok) trashed++;
            }
        }
        JSONValue j = JSONValue.emptyObject;
        j["ok"] = true;
        j["invalidatedCount"] = cast(int) affected.length;
        j["emailCleanupCount"] = trashed;
        return HttpResponse.json(200, j);
    }

    if (req.method == "GET" && req.path.startsWith("/api/messages/"))
    {
        auto id = req.path["/api/messages/".length .. $];
        MailMessage m;
        if (!store.getMessage(id, m))
            return HttpResponse.text(404, "text/plain; charset=utf-8", "Message not found");
        return HttpResponse.json(200, messageToJson(m));
    }

    return HttpResponse.text(404, "text/plain; charset=utf-8", "Not found");
}

private string statusReason(int st) @safe pure nothrow
{
    switch (st)
    {
    case 200: return "OK";
    case 201: return "Created";
    case 400: return "Bad Request";
    case 404: return "Not Found";
    case 500: return "Internal Server Error";
    default: return "OK";
    }
}

private void handleClient(ref GentMailConfig cfg, MailStore store, string dataDir, Socket client, Mutex storeMtx) @trusted
{
    scope (exit) client.close();
    ubyte[] buf;
    string head;
    while (head.indexOf("\r\n\r\n") < 0)
    {
        ubyte[4096] chunk;
        auto n = client.receive(chunk);
        if (n <= 0)
            return;
        buf ~= chunk[0 .. n];
        head = cast(string) buf;
        if (buf.length > 65_536 && head.indexOf("\r\n\r\n") < 0)
            return;
    }
    auto sep = head.indexOf("\r\n\r\n");
    auto headerPart = head[0 .. sep];
    auto rest = buf[sep + 4 .. $];
    auto lines = headerPart.lineSplitter();
    if (lines.empty)
        return;
    auto reqLine = lines.front;
    lines.popFront();
    auto parts = reqLine.split(" ");
    if (parts.length < 2)
        return;
    long contentLen = 0;
    foreach (line; lines)
    {
        auto lower = line.toLower;
        if (lower.startsWith("content-length:"))
        {
            try contentLen = line[line.indexOf(':') + 1 .. $].strip.to!long;
            catch (Exception) {}
        }
    }
    while (cast(long) rest.length < contentLen)
    {
        ubyte[4096] chunk;
        auto n = client.receive(chunk);
        if (n <= 0)
            break;
        rest ~= chunk[0 .. n];
    }

    auto rawTarget = parts[1];
    auto qIdx = rawTarget.indexOf('?');
    HttpRequest req;
    req.method = parts[0];
    req.path = qIdx >= 0 ? rawTarget[0 .. qIdx] : rawTarget;
    req.query = qIdx >= 0 ? rawTarget[qIdx + 1 .. $] : "";
    if (contentLen > 0 && cast(long) rest.length >= contentLen)
        req.bodyText = cast(string) rest[0 .. cast(size_t) contentLen];

    auto resp = dispatchRequest(cfg, store, dataDir, req, storeMtx);
    auto hdr = format("HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n",
        resp.status, statusReason(resp.status), resp.contentType, resp.bodyBytes.length);
    client.send(cast(const(ubyte)[]) hdr);
    if (resp.bodyBytes.length)
        client.send(resp.bodyBytes);
    client.shutdown(SocketShutdown.SEND);
}

/// Blocking HTTP server loop.
void runServer(ref GentMailConfig cfg, MailStore store, string dataDir, string bindHost = "", ushort bindPort = 0) @trusted
{
    auto host = bindHost.length ? bindHost : cfg.listenHost;
    auto port = bindPort ? bindPort : cfg.listenPort;
    auto listener = new TcpSocket();
    listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, 1);
    listener.bind(new InternetAddress(host, port));
    listener.listen(32);
    auto storeMtx = new Mutex();
    while (true)
    {
        auto client = listener.accept();
        try
            handleClient(cfg, store, dataDir, client, storeMtx);
        catch (Exception) {}
    }
}

/// Best-effort background loopback server starter for the desktop GUI.
bool tryStartBackgroundServer(GentMailConfig cfg, string dbPath, string dataDir) @trusted
{
    try
    {
        auto listener = new TcpSocket();
        listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, 1);
        listener.bind(new InternetAddress(cfg.listenHost, cfg.listenPort));
        listener.listen(32);
        auto t = new Thread(() @trusted {
            auto bgStore = new MailStore(dbPath);
            scope (exit) bgStore.close();
            auto storeMtx = new Mutex();
            while (true)
            {
                try
                {
                    auto client = listener.accept();
                    handleClient(cfg, bgStore, dataDir, client, storeMtx);
                }
                catch (Exception)
                {
                    break;
                }
            }
        });
        t.isDaemon = true;
        t.start();
        return true;
    }
    catch (Exception)
    {
        return false; // Already running via `gent-mail serve`
    }
}

unittest
{
    auto store = new MailStore(":memory:");
    scope (exit) store.close();
    GentMailConfig cfg;
    cfg.domain = "example.org";
    cfg.destinationEmail = "me@example.com";
    cfg.harnesses = defaultHarnesses("example.org");
    store.seedHarnesses(cfg.harnesses);

    HttpRequest healthReq = HttpRequest("GET", "/api/health", "", "");
    auto h = dispatchRequest(cfg, store, ".", healthReq);
    assert(h.status == 200);
    auto hj = parseJSON(cast(string) h.bodyBytes);
    assert(hj["ok"].type == JSONType.true_);

    HttpRequest badRpt = HttpRequest("GET", "/reports/../secret.html", "", "");
    assert(dispatchRequest(cfg, store, ".", badRpt).status == 400);

    HttpRequest idxReq = HttpRequest("GET", "/", "", "");
    auto idx = dispatchRequest(cfg, store, ".", idxReq);
    assert(idx.status == 200);
    assert((cast(string) idx.bodyBytes).canFind("gent_mail_merge_topics"));

    HttpRequest liveReq = HttpRequest("GET", "/viewer/live", "", "");
    auto lv = dispatchRequest(cfg, store, ".", liveReq);
    assert(lv.status == 200);
    assert((cast(string) lv.bodyBytes).canFind("Context-Locked Report"));

    HttpRequest compReq = HttpRequest("POST", "/api/compose", "",
        `{"sourceConversationId":"conv-x","subject":"Combined Plan","body":"Drafting together","referencedTopicIds":["t1"]}`);
    assert(dispatchRequest(cfg, store, ".", compReq).status == 201);
    auto trReq = HttpRequest("GET", "/api/topics", "", "");
    auto tr = dispatchRequest(cfg, store, ".", trReq);
    assert(tr.status == 200 && (cast(string) tr.bodyBytes).canFind("Combined Plan"));
}
