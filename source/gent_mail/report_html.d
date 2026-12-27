module gent_mail.report_html;

import std.algorithm : startsWith;
import std.array : appender, join, replace, split;
import std.file : exists, mkdirRecurse, write;
import std.format : format;
import std.path : buildPath;
import std.string : indexOf, lineSplitter, strip;

import gent_mail.model : ActivityLogItem, BoilerplateItem, FileChip, harnessDisplayName, ReportSection;
import gent_mail.store : isoNowUtc, newMessageId;

struct ReportMeta
{
    string id;
    string title;
    string harness;
    string conversationId;
    string deeplink;
    string status = "needs_followup";
    string createdAt;
}

struct GeneratedReport
{
    string id;
    string diskPath;
    string httpUrl;
    string html;
}

string escapeHtml(string s) @safe pure
{
    auto buf = appender!string;
    buf.reserve(s.length + 16);
    foreach (char c; s)
    {
        switch (c)
        {
        case '&': buf.put("&amp;"); break;
        case '<': buf.put("&lt;"); break;
        case '>': buf.put("&gt;"); break;
        case '"': buf.put("&quot;"); break;
        case '\'': buf.put("&#39;"); break;
        default: buf.put(c); break;
        }
    }
    return buf.data;
}

private string renderInlineMarkdown(string text) @safe
{
    // Escape first, then handle inline code, bold, italic, and markdown links safely.
    string s = escapeHtml(text);

    // Inline code `...`
    auto outBuf = appender!string;
    size_t i = 0;
    while (i < s.length)
    {
        if (s[i] == '`')
        {
            auto end = s[i + 1 .. $].indexOf('`');
            if (end >= 0)
            {
                outBuf.put("<code>");
                outBuf.put(s[i + 1 .. i + 1 + end]);
                outBuf.put("</code>");
                i += end + 2;
                continue;
            }
        }
        if (i + 1 < s.length && s[i] == '*' && s[i + 1] == '*')
        {
            auto end = s[i + 2 .. $].indexOf("**");
            if (end > 0)
            {
                outBuf.put("<strong>");
                outBuf.put(s[i + 2 .. i + 2 + end]);
                outBuf.put("</strong>");
                i += end + 4;
                continue;
            }
        }
        if (s[i] == '[')
        {
            auto closeBr = s[i + 1 .. $].indexOf("](");
            if (closeBr > 0)
            {
                auto urlStart = i + 1 + closeBr + 2;
                auto closePar = s[urlStart .. $].indexOf(')');
                if (closePar > 0)
                {
                    auto label = s[i + 1 .. i + 1 + closeBr];
                    auto url = s[urlStart .. urlStart + closePar];
                    if (url.startsWith("http://") || url.startsWith("https://")
                        || url.startsWith("mailto:") || url.startsWith("/")
                        || url.startsWith("#"))
                    {
                        outBuf.put(`<a href="` ~ url ~ `">` ~ label ~ `</a>`);
                        i = urlStart + closePar + 1;
                        continue;
                    }
                }
            }
        }
        outBuf.put(s[i]);
        i++;
    }
    return outBuf.data;
}

/// Convert Markdown into semantic HTML body fragments with shadcn/ui-friendly tags.
string markdownToHtml(string md) @safe
{
    auto outBuf = appender!string;
    bool inCode = false;
    bool inList = false;
    bool inTable = false;
    bool tableHeaderPending = false;
    string codeLang;

    void closeList()
    {
        if (inList)
        {
            outBuf.put("</ul>\n");
            inList = false;
        }
    }

    void closeTable()
    {
        if (inTable)
        {
            outBuf.put("</tbody></table></div>\n");
            inTable = false;
            tableHeaderPending = false;
        }
    }

    foreach (rawLine; md.lineSplitter())
    {
        auto line = rawLine;
        auto trimmed = line.strip;

        if (trimmed.startsWith("```"))
        {
            closeList();
            closeTable();
            if (!inCode)
            {
                inCode = true;
                codeLang = trimmed.length > 3 ? trimmed[3 .. $].strip : "";
                outBuf.put(`<pre><code` ~ (codeLang.length ? ` data-lang="` ~ escapeHtml(codeLang) ~ `"` : "") ~ `>`);
            }
            else
            {
                inCode = false;
                outBuf.put("</code></pre>\n");
            }
            continue;
        }
        if (inCode)
        {
            outBuf.put(escapeHtml(line));
            outBuf.put('\n');
            continue;
        }
        if (!trimmed.length)
        {
            closeList();
            closeTable();
            continue;
        }
        if (trimmed.startsWith("|") && trimmed.length > 1 && trimmed[$ - 1] == '|')
        {
            closeList();
            auto cells = trimmed[1 .. $ - 1].split("|");
            bool isSep = true;
            foreach (c; cells)
            {
                auto cs = c.strip;
                if (!cs.length)
                    continue;
                foreach (ch; cs)
                    if (ch != '-' && ch != ':' && ch != ' ')
                        isSep = false;
            }
            if (isSep && inTable && tableHeaderPending)
            {
                tableHeaderPending = false;
                outBuf.put("</thead><tbody>\n");
                continue;
            }
            if (!inTable)
            {
                inTable = true;
                tableHeaderPending = true;
                outBuf.put(`<div class="table-wrap"><table><thead><tr>`);
                foreach (c; cells)
                    outBuf.put("<th>" ~ renderInlineMarkdown(c.strip) ~ "</th>");
                outBuf.put("</tr>\n");
            }
            else
            {
                if (tableHeaderPending)
                {
                    tableHeaderPending = false;
                    outBuf.put("</thead><tbody>\n");
                }
                outBuf.put("<tr>");
                foreach (c; cells)
                    outBuf.put("<td>" ~ renderInlineMarkdown(c.strip) ~ "</td>");
                outBuf.put("</tr>\n");
            }
            continue;
        }
        else
        {
            closeTable();
        }

        if (trimmed.startsWith("### "))
        {
            closeList();
            outBuf.put("<h3>" ~ renderInlineMarkdown(trimmed[4 .. $]) ~ "</h3>\n");
        }
        else if (trimmed.startsWith("## "))
        {
            closeList();
            outBuf.put("<h2>" ~ renderInlineMarkdown(trimmed[3 .. $]) ~ "</h2>\n");
        }
        else if (trimmed.startsWith("# "))
        {
            closeList();
            outBuf.put("<h1>" ~ renderInlineMarkdown(trimmed[2 .. $]) ~ "</h1>\n");
        }
        else if (trimmed.startsWith("- ") || trimmed.startsWith("* "))
        {
            if (!inList)
            {
                outBuf.put("<ul>\n");
                inList = true;
            }
            outBuf.put("<li>" ~ renderInlineMarkdown(trimmed[2 .. $]) ~ "</li>\n");
        }
        else if (trimmed.startsWith("> "))
        {
            closeList();
            outBuf.put("<blockquote>" ~ renderInlineMarkdown(trimmed[2 .. $]) ~ "</blockquote>\n");
        }
        else
        {
            closeList();
            outBuf.put("<p>" ~ renderInlineMarkdown(trimmed) ~ "</p>\n");
        }
    }
    if (inCode)
        outBuf.put("</code></pre>\n");
    closeList();
    closeTable();
    return outBuf.data;
}

/// Parse Markdown into structured sections for the native DUI preview panel.
ReportSection[] parseReportPreview(string md) @safe
{
    ReportSection[] sections;
    bool inCode = false;
    string[] codeBuf;
    string[] listBuf;
    string[][] tableBuf;

    void flushList()
    {
        if (listBuf.length)
        {
            ReportSection s;
            s.kind = "list";
            s.items = listBuf.dup;
            sections ~= s;
            listBuf.length = 0;
        }
    }

    void flushTable()
    {
        if (tableBuf.length)
        {
            ReportSection s;
            s.kind = "table";
            s.rows = tableBuf.dup;
            sections ~= s;
            tableBuf.length = 0;
        }
    }

    foreach (line; md.lineSplitter())
    {
        auto t = line.strip;
        if (t.startsWith("```"))
        {
            flushList();
            flushTable();
            if (!inCode)
            {
                inCode = true;
                codeBuf.length = 0;
            }
            else
            {
                inCode = false;
                ReportSection s;
                s.kind = "code";
                s.text = codeBuf.join("\n");
                sections ~= s;
                codeBuf.length = 0;
            }
            continue;
        }
        if (inCode)
        {
            codeBuf ~= line;
            continue;
        }
        if (!t.length)
        {
            flushList();
            flushTable();
            continue;
        }
        if (t.startsWith("|") && t.length > 1 && t[$ - 1] == '|')
        {
            flushList();
            auto rawCells = t[1 .. $ - 1].split("|");
            bool isSep = true;
            string[] row;
            foreach (c; rawCells)
            {
                auto cs = c.strip;
                row ~= cs;
                foreach (ch; cs)
                    if (ch != '-' && ch != ':' && ch != ' ')
                        isSep = false;
            }
            if (!isSep)
                tableBuf ~= row;
            continue;
        }
        flushTable();
        if (t.startsWith("- ") || t.startsWith("* "))
        {
            listBuf ~= t[2 .. $].strip;
            continue;
        }
        flushList();
        if (t.startsWith("### "))
            sections ~= ReportSection("h3", t[4 .. $].strip);
        else if (t.startsWith("## "))
            sections ~= ReportSection("h2", t[3 .. $].strip);
        else if (t.startsWith("# "))
            sections ~= ReportSection("h1", t[2 .. $].strip);
        else if (t.startsWith("> "))
            sections ~= ReportSection("quote", t[2 .. $].strip);
        else
            sections ~= ReportSection("p", t);
    }
    if (inCode && codeBuf.length)
        sections ~= ReportSection("code", codeBuf.join("\n"));
    flushList();
    flushTable();
    return sections;
}

/// Render Antigravity-style file/diff chips (`M↓`, `{}`, `<>`, `+N`, `-M`).
string renderFileChipsHtml(const FileChip[] chips) @safe
{
    if (!chips.length)
        return "";
    auto buf = appender!string;
    buf.put(`<div class="chip-row">`);
    foreach (ref c; chips)
    {
        string icon = "&#9633;";
        string cls = "other";
        switch (c.kind)
        {
        case "md": icon = "M&#8595;"; cls = "md"; break;
        case "json": icon = "{}"; cls = "json"; break;
        case "code": icon = "&lt;&gt;"; cls = "code"; break;
        case "config": icon = "&#9881;"; cls = "config"; break;
        case "doc": icon = "&#128196;"; cls = "doc"; break;
        default: break;
        }
        auto lbl = escapeHtml(c.label.length ? c.label : c.path);
        buf.put(`<span class="file-chip chip-` ~ cls ~ `" title="` ~ escapeHtml(c.path) ~ `">`);
        buf.put(`<span class="chip-icon">` ~ icon ~ `</span>`);
        buf.put(`<span class="chip-label">` ~ lbl ~ `</span>`);
        if (c.added > 0)
            buf.put(`<span class="diff-add">+` ~ escapeHtml(format("%d", c.added)) ~ `</span>`);
        if (c.removed > 0)
            buf.put(`<span class="diff-del">-` ~ escapeHtml(format("%d", c.removed)) ~ `</span>`);
        buf.put(`</span>`);
    }
    buf.put(`</div>`);
    return buf.data;
}

/// Render collapsible `<details>` Activity Log (Layer 1) before Ending Boilerplate (Layer 3).
string renderLayersDetailsHtml(const ActivityLogItem[] activityLog, const BoilerplateItem[] endingBoilerplate) @safe
{
    auto buf = appender!string;
    if (activityLog.length)
    {
        long totalMs = 0;
        foreach (ref a; activityLog) totalMs += a.durationMs;
        buf.put(`<details class="layer-box"><summary><strong>Activity Log</strong> <span class="layer-meta">`
            ~ format("%d step(s)", activityLog.length)
            ~ (totalMs > 0 ? format(" &middot; Worked for %.1fs", totalMs / 1000.0) : "")
            ~ `</span></summary><ul class="layer-list">`);
        foreach (ref a; activityLog)
        {
            buf.put(`<li><span class="layer-tag">` ~ escapeHtml(a.kind) ~ `</span> ` ~ escapeHtml(a.label));
            if (a.durationMs > 0)
                buf.put(format(` <span class="layer-meta">[%.1fs]</span>`, a.durationMs / 1000.0));
            if (a.detail.length)
                buf.put(`<div class="layer-detail">` ~ escapeHtml(a.detail) ~ `</div>`);
            if (a.fileChips.length)
                buf.put(renderFileChipsHtml(a.fileChips));
            if (a.children.length)
            {
                buf.put(`<ul class="layer-sub">`);
                foreach (ref ch; a.children)
                    buf.put(`<li>` ~ escapeHtml(ch.label) ~ `</li>`);
                buf.put(`</ul>`);
            }
            buf.put(`</li>`);
        }
        buf.put(`</ul></details>`);
    }
    if (endingBoilerplate.length)
    {
        buf.put(`<details class="layer-box"><summary><strong>Ending Boilerplate</strong> <span class="layer-meta">`
            ~ format("%d check(s)", endingBoilerplate.length)
            ~ `</span></summary><ul class="layer-list">`);
        foreach (ref b; endingBoilerplate)
        {
            auto mark = b.status == "warn" ? "&#9888;" : (b.status == "info" ? "&#8505;" : "&#10003;");
            buf.put(`<li><span class="chk-` ~ escapeHtml(b.status) ~ `">` ~ mark ~ `</span> ` ~ escapeHtml(b.label));
            if (b.detail.length)
                buf.put(`<div class="layer-detail">` ~ escapeHtml(b.detail) ~ `</div>`);
            buf.put(`</li>`);
        }
        buf.put(`</ul></details>`);
    }
    return buf.data;
}

/// Wrap semantic HTML fragment in a self-contained shadcn/ui + solid-ui styled HTML5 report.
string buildShadcnReportHtml(const ref ReportMeta meta, string contentHtml) @safe
{
    auto titleEsc = escapeHtml(meta.title.length ? meta.title : "Gent Mail Report");
    auto harnessEsc = escapeHtml(harnessDisplayName(meta.harness));
    auto cidEsc = escapeHtml(meta.conversationId.length ? meta.conversationId : "standalone");
    auto statusEsc = escapeHtml(meta.status.length ? meta.status : "open");
    auto tsEsc = escapeHtml(meta.createdAt.length ? meta.createdAt : "");
    string linkHtml = "";
    if (meta.deeplink.length)
    {
        auto dlEsc = escapeHtml(meta.deeplink);
        linkHtml = `<a class="btn-outline" href="` ~ dlEsc ~ `">Open chat</a>`;
    }

    return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>` ~ titleEsc ~ ` — Gent Mail Report</title>
<style>
:root {
  color-scheme: light dark;
  --background: #ffffff;
  --foreground: #09090b;
  --card: #f8fafc;
  --card-foreground: #09090b;
  --muted: #f1f5f9;
  --muted-foreground: #64748b;
  --border: #e2e8f0;
  --primary: #2563eb;
  --primary-soft: rgba(37, 99, 235, 0.12);
  --ring: #3b82f6;
  --radius: 10px;
}
@media (prefers-color-scheme: dark) {
  :root:not([data-theme="light"]) {
    --background: #0b0f17;
    --foreground: #f1f5f9;
    --card: #111827;
    --card-foreground: #f1f5f9;
    --muted: #1e293b;
    --muted-foreground: #94a3b8;
    --border: #1e293b;
    --primary: #60a5fa;
    --primary-soft: rgba(96, 165, 250, 0.16);
    --ring: #60a5fa;
  }
}
:root[data-theme="dark"] {
  --background: #0b0f17;
  --foreground: #f1f5f9;
  --card: #111827;
  --card-foreground: #f1f5f9;
  --muted: #1e293b;
  --muted-foreground: #94a3b8;
  --border: #1e293b;
  --primary: #60a5fa;
  --primary-soft: rgba(96, 165, 250, 0.16);
  --ring: #60a5fa;
}
* { box-sizing: border-box; }
html, body { margin: 0; padding: 0; background: var(--background); color: var(--foreground); font-family: ui-sans-serif, system-ui, -apple-system, "Segoe UI", Roboto, sans-serif; line-height: 1.6; }
header.topbar { position: sticky; top: 0; z-index: 10; display: flex; align-items: center; justify-content: space-between; gap: 12px; padding: 14px 24px; background: var(--background); border-bottom: 1px solid var(--border); }
.brand { display: flex; align-items: center; gap: 10px; min-width: 0; }
.badge { display: inline-flex; align-items: center; padding: 2px 9px; border-radius: 999px; font-size: 12px; font-weight: 600; background: var(--primary-soft); color: var(--primary); border: 1px solid var(--border); white-space: nowrap; }
.badge.muted { background: var(--muted); color: var(--muted-foreground); }
.actions { display: flex; align-items: center; gap: 8px; }
.btn-outline, .theme-btn { display: inline-flex; align-items: center; justify-content: center; gap: 6px; padding: 6px 12px; font-size: 12px; font-weight: 500; border-radius: 8px; border: 1px solid var(--border); background: var(--card); color: var(--foreground); text-decoration: none; cursor: pointer; }
.btn-outline:hover, .theme-btn:hover { background: var(--muted); }
.theme-btn { width: 32px; height: 32px; padding: 0; }
main { max-width: 900px; margin: 0 auto; padding: 28px 24px 64px; }
.meta-card { background: var(--card); border: 1px solid var(--border); border-radius: var(--radius); padding: 18px 20px; margin-bottom: 24px; }
.meta-card h1 { margin: 0 0 8px; font-size: 24px; line-height: 1.25; letter-spacing: -0.02em; }
.meta-row { display: flex; flex-wrap: wrap; gap: 8px 16px; font-size: 13px; color: var(--muted-foreground); }
article h1 { font-size: 24px; margin: 28px 0 10px; letter-spacing: -0.02em; }
article h2 { font-size: 19px; margin: 26px 0 10px; padding-bottom: 6px; border-bottom: 1px solid var(--border); }
article h3 { font-size: 16px; margin: 20px 0 8px; }
article p { margin: 10px 0; }
article ul { margin: 10px 0 14px; padding-left: 22px; }
article li { margin: 4px 0; }
article blockquote { margin: 14px 0; padding: 12px 16px; border-left: 3px solid var(--primary); background: var(--card); border-radius: 0 8px 8px 0; color: var(--muted-foreground); }
article pre { overflow-x: auto; padding: 14px 16px; border-radius: var(--radius); background: var(--card); border: 1px solid var(--border); font-size: 13px; }
article code { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 0.9em; background: var(--muted); padding: 1px 5px; border-radius: 5px; }
article pre code { background: transparent; padding: 0; }
.table-wrap { overflow-x: auto; margin: 14px 0; border: 1px solid var(--border); border-radius: var(--radius); }
table { width: 100%; border-collapse: collapse; font-size: 14px; }
th, td { text-align: left; padding: 10px 12px; border-bottom: 1px solid var(--border); }
th { background: var(--card); font-weight: 600; font-size: 12px; text-transform: uppercase; letter-spacing: 0.04em; color: var(--muted-foreground); }
tr:last-child td { border-bottom: none; }
a { color: var(--primary); text-decoration: underline; text-underline-offset: 2px; }
.chip-row { display: flex; flex-wrap: wrap; gap: 6px; margin: 10px 0; }
.file-chip { display: inline-flex; align-items: center; gap: 6px; padding: 3px 8px; border-radius: 7px; font-size: 12px; border: 1px solid var(--border); background: var(--card); font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }
.chip-icon { font-weight: 700; color: var(--primary); }
.diff-add { color: #16a34a; font-weight: 600; }
.diff-del { color: #dc2626; font-weight: 600; }
details.layer-box { margin: 14px 0; border: 1px solid var(--border); border-radius: var(--radius); background: var(--card); padding: 10px 14px; }
details.layer-box summary { cursor: pointer; font-size: 13px; display: flex; align-items: center; justify-content: space-between; }
.layer-meta { font-size: 11px; color: var(--muted-foreground); font-weight: 400; }
.layer-list { margin: 10px 0 0; padding-left: 18px; font-size: 13px; }
.layer-sub { margin: 4px 0; padding-left: 18px; color: var(--muted-foreground); }
.layer-tag { font-size: 10px; text-transform: uppercase; letter-spacing: 0.04em; padding: 1px 5px; border-radius: 4px; background: var(--muted); color: var(--muted-foreground); margin-right: 4px; }
.layer-detail { font-size: 12px; color: var(--muted-foreground); margin-top: 2px; }
.chk-pass { color: #16a34a; font-weight: 700; }
.chk-warn { color: #d97706; font-weight: 700; }
</style>
</head>
<body>
<header class="topbar">
  <div class="brand">
    <span class="badge">` ~ harnessEsc ~ `</span>
    <span class="badge muted">` ~ statusEsc ~ `</span>
  </div>
  <div class="actions">
    ` ~ linkHtml ~ `
    <button class="theme-btn" id="themeToggle" type="button" title="Toggle light/dark theme" aria-label="Toggle light/dark theme">&#9680;</button>
  </div>
</header>
<main>
  <section class="meta-card">
    <h1>` ~ titleEsc ~ `</h1>
    <div class="meta-row">
      <span>Conversation: <code>` ~ cidEsc ~ `</code></span>
      ` ~ (tsEsc.length ? `<span>Generated: ` ~ tsEsc ~ `</span>` : "") ~ `
    </div>
  </section>
  <article>
` ~ contentHtml ~ `
  </article>
</main>
<script>
(function(){
  const btn = document.getElementById('themeToggle');
  const mq = window.matchMedia('(prefers-color-scheme: dark)');
  let manual = null;
  function apply(){
    if (manual) document.documentElement.setAttribute('data-theme', manual);
    else document.documentElement.removeAttribute('data-theme');
  }
  mq.addEventListener('change', () => { manual = null; apply(); });
  btn.addEventListener('click', () => {
    const isDark = manual ? manual === 'dark' : mq.matches;
    manual = isDark ? 'light' : 'dark';
    apply();
  });
})();
</script>
</body>
</html>`;
}

GeneratedReport writeReportToDisk(string dataDir, string listenHost, ushort listenPort,
    ReportMeta meta, string sourceText, bool isHtml) @trusted
{
    if (!meta.id.length)
        meta.id = newMessageId("rpt");
    if (!meta.createdAt.length)
        meta.createdAt = isoNowUtc();
    auto reportsDir = buildPath(dataDir, "reports");
    if (!exists(reportsDir))
        mkdirRecurse(reportsDir);
    auto bodyHtml = isHtml ? sourceText : markdownToHtml(sourceText);
    auto fullHtml = buildShadcnReportHtml(meta, bodyHtml);
    auto diskPath = buildPath(reportsDir, meta.id ~ ".html");
    write(diskPath, fullHtml);
    auto host = listenHost.length ? listenHost : "127.0.0.1";
    auto httpUrl = format("http://%s:%d/reports/%s.html", host, listenPort, meta.id);
    return GeneratedReport(meta.id, diskPath, httpUrl, fullHtml);
}

unittest
{
    import std.algorithm : canFind;

    const md = "# Audit\n\nSummary with `code` and **bold**.\n\n| Item | Status |\n| --- | --- |\n| Build | Pass |\n\n- Check 1\n- Check 2\n";
    auto htmlFrag = markdownToHtml(md);
    assert(htmlFrag.canFind("<h1>Audit</h1>"));
    assert(htmlFrag.canFind("<code>code</code>"));
    assert(htmlFrag.canFind("<strong>bold</strong>"));
    assert(htmlFrag.canFind("<th>Item</th>"));
    assert(htmlFrag.canFind("<td>Pass</td>"));
    assert(htmlFrag.canFind("<li>Check 1</li>"));

    ReportMeta meta;
    meta.id = "rpt-test";
    meta.title = "Audit";
    meta.harness = "agy";
    meta.conversationId = "c-1";
    auto page = buildShadcnReportHtml(meta, htmlFrag);
    assert(page.canFind("--background:"));
    assert(page.canFind("prefers-color-scheme: dark"));
    assert(page.canFind("id=\"themeToggle\""));

    auto parsed = parseReportPreview(md);
    assert(parsed.length == 4);
    assert(parsed[0].kind == "h1");
    assert(parsed[2].kind == "table" && parsed[2].rows.length == 2);
}
