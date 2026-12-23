module gent_mail.server;

import core.sync.mutex : Mutex;
import core.thread : Thread;
import std.algorithm : canFind, endsWith, startsWith;
import std.conv : to;
import std.file : exists, read, readText;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath;
import std.socket : Address, InternetAddress, Socket, SocketOption, SocketOptionLevel, SocketShutdown, TcpSocket;
import std.string : indexOf, lineSplitter, split, strip, toLower;

import gent_mail.config : addressForHarness, GentMailConfig, gentMailDataDir;
import gent_mail.dns_wizard : buildDnsPlan;
import gent_mail.email_bridge : deliverReplyViaAgentBus, mirrorEmail, trashMirroredEmail;
import gent_mail.model;
import gent_mail.report_html : ReportMeta, writeReportToDisk;
import gent_mail.store : MailStore;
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
  --bg: #ffffff;
  --fg: #09090b;
  --panel: #f8fafc;
  --muted: #f1f5f9;
  --muted-fg: #64748b;
  --border: #e2e8f0;
  --primary: #2563eb;
  --primary-soft: rgba(37, 99, 235, 0.12);
  --danger: #dc2626;
  --radius: 10px;
}
@media (prefers-color-scheme: dark) {
  :root:not([data-theme="light"]) {
    --bg: #0b0f17;
    --fg: #f1f5f9;
    --panel: #111827;
    --muted: #1e293b;
    --muted-fg: #94a3b8;
    --border: #1e293b;
    --primary: #60a5fa;
    --primary-soft: rgba(96, 165, 250, 0.16);
    --danger: #f87171;
  }
}
:root[data-theme="dark"] {
  --bg: #0b0f17;
  --fg: #f1f5f9;
  --panel: #111827;
  --muted: #1e293b;
  --muted-fg: #94a3b8;
  --border: #1e293b;
  --primary: #60a5fa;
  --primary-soft: rgba(96, 165, 250, 0.16);
  --danger: #f87171;
}
* { box-sizing: border-box; }
html, body { height: 100%; margin: 0; font-family: ui-sans-serif, system-ui, -apple-system, "Segoe UI", sans-serif; background: var(--bg); color: var(--fg); }
.app { display: flex; flex-direction: column; height: 100vh; }
header.bar { height: 48px; padding: 0 14px; border-bottom: 1px solid var(--border); display: flex; align-items: center; gap: 10px; background: var(--panel); }
header.bar img { width: 22px; height: 22px; }
header.bar .title { font-weight: 600; font-size: 14px; }
header.bar .pill { font-size: 11px; padding: 2px 8px; border-radius: 999px; background: var(--primary-soft); color: var(--primary); font-weight: 600; }
header.bar .spacer { flex: 1; }
header.bar input { width: 240px; max-width: 32vw; padding: 5px 10px; border-radius: 8px; border: 1px solid var(--border); background: var(--bg); color: var(--fg); font-size: 13px; }
button, .btn { padding: 6px 11px; font-size: 12px; font-weight: 500; border-radius: 8px; border: 1px solid var(--border); background: var(--bg); color: var(--fg); cursor: pointer; text-decoration: none; display: inline-flex; align-items: center; gap: 6px; }
button:hover, .btn:hover { background: var(--muted); }
button.primary { background: var(--primary); color: #fff; border-color: var(--primary); }
button.danger { color: var(--danger); }
button.theme { width: 32px; height: 32px; justify-content: center; padding: 0; }
.panes { flex: 1; display: grid; grid-template-columns: 220px 350px 1fr; min-height: 0; }
.pane { min-width: 0; min-height: 0; overflow-y: auto; border-right: 1px solid var(--border); display: flex; flex-direction: column; }
.pane:last-child { border-right: none; }
.nav-sec { padding: 12px; }
.nav-sec h4 { margin: 8px 6px 6px; font-size: 11px; text-transform: uppercase; letter-spacing: 0.05em; color: var(--muted-fg); }
.nav-item { display: flex; align-items: center; justify-content: space-between; width: 100%; border: none; background: transparent; padding: 7px 10px; border-radius: 8px; text-align: left; font-size: 13px; color: var(--fg); }
.nav-item.active, .nav-item:hover { background: var(--muted); }
.nav-item .cnt { font-size: 11px; color: var(--muted-fg); }
.msg-card { padding: 12px 14px; border-bottom: 1px solid var(--border); cursor: pointer; }
.msg-card:hover, .msg-card.active { background: var(--muted); }
.msg-top { display: flex; justify-content: space-between; gap: 8px; font-size: 11px; color: var(--muted-fg); margin-bottom: 4px; }
.msg-subj { font-size: 13px; font-weight: 600; margin-bottom: 4px; }
.msg-sum { font-size: 12px; color: var(--muted-fg); line-height: 1.4; }
.badge { font-size: 10px; font-weight: 600; padding: 2px 7px; border-radius: 999px; background: var(--primary-soft); color: var(--primary); }
.badge.inv { background: var(--muted); color: var(--muted-fg); text-decoration: line-through; }
.reader-head { padding: 16px 20px; border-bottom: 1px solid var(--border); background: var(--panel); }
.reader-head h2 { margin: 0 0 6px; font-size: 18px; }
.reader-meta { font-size: 12px; color: var(--muted-fg); display: flex; flex-wrap: wrap; gap: 10px; margin-bottom: 10px; }
.reader-body { padding: 14px 20px; border-bottom: 1px solid var(--border); font-size: 14px; line-height: 1.5; }
.report-wrap { flex: 1; min-height: 260px; display: flex; flex-direction: column; }
.report-wrap iframe { flex: 1; width: 100%; border: none; background: var(--bg); }
.reply-box { padding: 12px 20px; border-top: 1px solid var(--border); display: flex; gap: 8px; background: var(--panel); }
.reply-box textarea { flex: 1; min-height: 44px; resize: vertical; padding: 8px 10px; border-radius: 8px; border: 1px solid var(--border); background: var(--bg); color: var(--fg); font: inherit; font-size: 13px; }
.empty { padding: 28px; color: var(--muted-fg); font-size: 13px; }
@media (max-width: 900px) { .panes { grid-template-columns: 1fr; } .pane { border-right: none; border-bottom: 1px solid var(--border); } }
</style>
</head>
<body>
<div class="app">
  <header class="bar">
    <img src="/icon.svg" alt="Gent Mail">
    <span class="title">Gent Mail</span>
    <span class="pill" id="domainPill">v` ~ gentMailVersion ~ `</span>
    <div class="spacer"></div>
    <input id="searchBox" type="search" placeholder="Search follow-ups..." aria-label="Search follow-ups">
    <button type="button" id="refreshBtn">Refresh</button>
    <button class="theme" type="button" id="themeToggle" title="Toggle light/dark theme" aria-label="Toggle light/dark theme">&#9680;</button>
  </header>
  <div class="panes">
    <aside class="pane">
      <div class="nav-sec">
        <h4>Mailboxes</h4>
        <button class="nav-item active" data-filter="needs_followup"><span>Follow-ups</span><span class="cnt" id="cntFollow">0</span></button>
        <button class="nav-item" data-filter=""><span>All mail</span><span class="cnt" id="cntAll">0</span></button>
        <button class="nav-item" data-filter="replied"><span>Replied</span><span class="cnt" id="cntRep">0</span></button>
        <button class="nav-item" data-filter="invalidated"><span>Invalidated</span><span class="cnt" id="cntInv">0</span></button>
        <h4>Harnesses</h4>
        <div id="harnessNav"></div>
      </div>
    </aside>
    <section class="pane" id="listPane"><div class="empty">Loading messages...</div></section>
    <main class="pane" id="readerPane"><div class="empty">Select a message to inspect its deeplink, reply via agent-bus, and view the attached HTML report.</div></main>
  </div>
</div>
<script>
(function(){
  const btn = document.getElementById('themeToggle');
  const mq = window.matchMedia('(prefers-color-scheme: dark)');
  let manual = null;
  function applyTheme(){ if (manual) document.documentElement.setAttribute('data-theme', manual); else document.documentElement.removeAttribute('data-theme'); }
  mq.addEventListener('change', () => { manual = null; applyTheme(); });
  btn.addEventListener('click', () => { manual = (manual ? manual === 'dark' : mq.matches) ? 'light' : 'dark'; applyTheme(); });

  let statusFilter = 'needs_followup', harnessFilter = '', selectedId = '', messages = [];

  async function loadAll() {
    const q = encodeURIComponent(document.getElementById('searchBox').value || '');
    const st = encodeURIComponent(statusFilter);
    const hr = encodeURIComponent(harnessFilter);
    const [mRes, hRes, sRes] = await Promise.all([
      fetch('/api/messages?status=' + st + '&harness=' + hr + '&q=' + q),
      fetch('/api/harnesses'),
      fetch('/api/health')
    ]);
    messages = (await mRes.json()).messages || [];
    const harnesses = (await hRes.json()).harnesses || [];
    const health = await sRes.json();
    document.getElementById('cntFollow').textContent = health.needsFollowup ?? 0;
    document.getElementById('cntAll').textContent = health.total ?? 0;
    document.getElementById('cntRep').textContent = health.replied ?? 0;
    document.getElementById('cntInv').textContent = health.invalidated ?? 0;
    const hNav = document.getElementById('harnessNav');
    hNav.innerHTML = '';
    for (const h of harnesses) {
      const b = document.createElement('button');
      b.className = 'nav-item' + (harnessFilter === h.id ? ' active' : '');
      b.innerHTML = '<span>' + h.displayName + '</span><span class="cnt">' + (health.byHarness?.[h.id] ?? 0) + '</span>';
      b.onclick = () => { harnessFilter = harnessFilter === h.id ? '' : h.id; loadAll(); };
      hNav.appendChild(b);
    }
    renderList();
    if (messages.length && !messages.find(x => x.id === selectedId)) selectedId = messages[0].id;
    renderReader();
  }

  function esc(s){ return String(s||'').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c])); }

  function renderList() {
    const pane = document.getElementById('listPane');
    if (!messages.length) { pane.innerHTML = '<div class="empty">No messages in this mailbox.</div>'; return; }
    pane.innerHTML = messages.map(m =>
      '<div class="msg-card' + (m.id === selectedId ? ' active' : '') + '" data-id="' + esc(m.id) + '">' +
      '<div class="msg-top"><span>' + esc(m.harness) + '</span><span class="badge' + (m.status === 'invalidated' ? ' inv' : '') + '">' + esc(m.status) + '</span></div>' +
      '<div class="msg-subj">' + esc(m.subject) + '</div>' +
      '<div class="msg-sum">' + esc(m.summary || m.bodyText) + '</div></div>'
    ).join('');
    pane.querySelectorAll('.msg-card').forEach(el => {
      el.onclick = () => { selectedId = el.dataset.id; renderList(); renderReader(); };
    });
  }

  function renderReader() {
    const pane = document.getElementById('readerPane');
    const m = messages.find(x => x.id === selectedId);
    if (!m) { pane.innerHTML = '<div class="empty">Select a message.</div>'; return; }
    const dl = m.deeplink ? '<a class="btn" href="' + esc(m.deeplink) + '">Open chat</a>' : '';
    const rptBtn = m.reportUrl ? '<a class="btn" target="_blank" href="' + esc(m.reportUrl) + '">Open report tab</a>' : '';
    const rptFrame = m.reportId ? '<div class="report-wrap"><iframe title="HTML report" src="/reports/' + esc(m.reportId) + '.html"></iframe></div>' : '<div class="empty">No attached HTML report.</div>';
    pane.innerHTML =
      '<div class="reader-head">' +
      '<h2>' + esc(m.subject) + '</h2>' +
      '<div class="reader-meta"><span>From: ' + esc(m.fromAddr) + '</span><span>Conv: ' + esc(m.conversationId) + '</span><span>Status: ' + esc(m.status) + '</span></div>' +
      '<div style="display:flex;gap:8px;flex-wrap:wrap;">' + dl + rptBtn +
      '<button type="button" class="danger" id="invBtn">Invalidate &amp; clear email</button></div></div>' +
      '<div class="reader-body">' + esc(m.summary || m.bodyText) + (m.replyText ? '<p><strong>Your reply:</strong> ' + esc(m.replyText) + '</p>' : '') + '</div>' +
      rptFrame +
      '<div class="reply-box"><textarea id="replyText" placeholder="Reply to ' + esc(m.harness) + ' (delivered as email envelope via agent-bus)..."></textarea><button type="button" class="primary" id="replyBtn">Send reply</button></div>';
    document.getElementById('invBtn').onclick = async () => {
      await fetch('/api/conversations/' + encodeURIComponent(m.conversationId) + '/invalidate', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({reason:'Invalidated from web UI', deleteEmail:true}) });
      loadAll();
    };
    document.getElementById('replyBtn').onclick = async () => {
      const txt = document.getElementById('replyText').value.trim();
      if (!txt) return;
      await fetch('/api/messages/' + encodeURIComponent(m.id) + '/reply', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({text:txt, dryRun:true}) });
      loadAll();
    };
  }

  document.querySelectorAll('.nav-item[data-filter]').forEach(b => {
    b.onclick = () => {
      document.querySelectorAll('.nav-item[data-filter]').forEach(x => x.classList.remove('active'));
      b.classList.add('active');
      statusFilter = b.dataset.filter;
      loadAll();
    };
  });
  document.getElementById('refreshBtn').onclick = loadAll;
  document.getElementById('searchBox').addEventListener('input', () => loadAll());

  // WebMCP baseline (agent-operable-web-ui)
  if (document.modelContext && typeof document.modelContext.registerTool === 'function') {
    document.modelContext.registerTool({
      name: 'gent_mail_list_followups',
      description: 'List active follow-up messages in Gent Mail.',
      inputSchema: { type: 'object', properties: { harness: { type: 'string' } } },
      execute: async (args) => {
        const r = await fetch('/api/messages?status=needs_followup&harness=' + encodeURIComponent(args?.harness || ''));
        return await r.json();
      }
    });
    document.modelContext.registerTool({
      name: 'gent_mail_invalidate_conversation',
      description: 'Mark follow-ups for a conversation id invalidated and optionally delete mirrored email.',
      inputSchema: { type: 'object', properties: { conversationId: { type: 'string' }, reason: { type: 'string' } }, required: ['conversationId'] },
      execute: async (args) => {
        const r = await fetch('/api/conversations/' + encodeURIComponent(args.conversationId) + '/invalidate', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ reason: args.reason || 'Resolved via WebMCP', deleteEmail: false })
        });
        await loadAll();
        return await r.json();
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
            m.fromAddr = "fromAddr" in body && body["fromAddr"].str.length
                ? body["fromAddr"].str : addressForHarness(cfg, m.harness);
            m.toAddr = cfg.destinationEmail;
            m.subject = "subject" in body ? body["subject"].str : "Follow-up";
            m.summary = "summary" in body ? body["summary"].str : "";
            m.bodyText = "body" in body ? body["body"].str : m.summary;
            m.deeplink = "deeplink" in body ? body["deeplink"].str : "";
            m.needsFollowup = "needsFollowup" in body && body["needsFollowup"].type == JSONType.true_;
            m.status = m.needsFollowup ? MessageStatus.needsFollowup : MessageStatus.open;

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
            m = store.insertMessage(m);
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
    assert((cast(string) idx.bodyBytes).canFind("document.modelContext"));
}
