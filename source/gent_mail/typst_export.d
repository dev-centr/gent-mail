/// Generates clean Typst markup from a structured Gent Mail message and compiles
/// it to PDF using `typst.exe` when installed on PATH.
module gent_mail.typst_export;

import std.array : replace;
import std.conv : to;
import std.file : exists, mkdirRecurse, write;
import std.path : buildPath, dirName;
import std.process : Config, execute;
import std.string : lineSplitter, strip;

import gent_mail.model;

struct TypstExportResult
{
    bool ok;
    string typPath;
    string pdfPath;
    string detail;
}

private string escTypst(string s) @safe pure
{
    return s.replace(`\`, `\\`)
            .replace(`#`, `\#`)
            .replace(`[`, `\[`)
            .replace(`]`, `\]`)
            .replace(`$`, `\$`)
            .replace(`@`, `\@`)
            .replace(`<`, `\<`)
            .replace(`>`, `\>`)
            .replace(`_`, `\_`)
            .replace(`*`, `\*`);
}

/// Render a structured Gent Mail message (all 3 layers + file chips + optional report markdown)
/// into standalone Typst source suitable for `typst compile`.
string buildTypstSource(const ref MailMessage m, const ref TopicThread topic,
    const ref SourceConversation conv, string extraReportMd = "") @safe
{
    string doc = "#set page(paper: \"us-letter\", margin: (x: 0.75in, y: 0.75in))\n"
        ~ "#set text(size: 10.5pt, fill: rgb(\"#0F172A\"))\n"
        ~ "#set par(justify: false, leading: 0.65em)\n\n";

    doc ~= "#block(fill: rgb(\"#F8FAFC\"), stroke: 0.75pt + rgb(\"#E2E8F0\"), radius: 8pt, inset: 14pt, width: 100%)[\n";
    doc ~= "  #text(size: 8.5pt, weight: \"bold\", fill: rgb(\"#E0249A\"))[GENT MAIL REPORT]\n";
    doc ~= "  #v(4pt)\n";
    doc ~= "  #text(size: 16pt, weight: \"bold\")[" ~ escTypst(m.subject.length ? m.subject : "Report") ~ "]\n";
    doc ~= "  #v(6pt)\n";
    doc ~= "  #text(size: 9pt, fill: rgb(\"#475569\"))["
        ~ "Harness: " ~ escTypst(harnessDisplayName(m.harness))
        ~ " | Bucket: " ~ escTypst(conv.title.length ? conv.title : m.conversationId)
        ~ (conv.personaName.length ? (" (" ~ escTypst(conv.personaName) ~ ")") : "")
        ~ (topic.title.length ? (" | Topic: " ~ escTypst(topic.title)) : "")
        ~ " | Status: " ~ escTypst(m.status)
        ~ "]\n";
    doc ~= "]\n\n";

    // Layer 2 — Main Message Body
    doc ~= "== Message\n\n";
    if (m.greeting.length)
        doc ~= escTypst(m.greeting) ~ "\n\n";
    auto mainTxt = m.bodyMarkdown.length ? m.bodyMarkdown : (m.bodyText.length ? m.bodyText : m.summary);
    foreach (line; mainTxt.lineSplitter())
    {
        auto t = line.strip;
        if (!t.length)
        {
            doc ~= "\n";
            continue;
        }
        if (t.startsWithSafe("### "))
            doc ~= "=== " ~ escTypst(t[4 .. $]) ~ "\n";
        else if (t.startsWithSafe("## "))
            doc ~= "== " ~ escTypst(t[3 .. $]) ~ "\n";
        else if (t.startsWithSafe("# "))
            doc ~= "== " ~ escTypst(t[2 .. $]) ~ "\n";
        else if (t.startsWithSafe("- ") || t.startsWithSafe("* "))
            doc ~= "- " ~ escTypst(t[2 .. $]) ~ "\n";
        else
            doc ~= escTypst(t) ~ "\n";
    }
    if (m.signature.length)
        doc ~= "\n_" ~ escTypst(m.signature) ~ "_\n";

    // Antigravity file/diff chips
    if (m.fileChips.length)
    {
        doc ~= "\n== Changed Files & Artifacts\n\n";
        foreach (ref ch; m.fileChips)
        {
            doc ~= "- `" ~ escTypst(ch.path.replace("`", "'")) ~ "` (" ~ escTypst(ch.kind) ~ ")";
            if (ch.added > 0 || ch.removed > 0)
                doc ~= "  +" ~ ch.added.to!string ~ " / -" ~ ch.removed.to!string;
            doc ~= "\n";
        }
    }

    // Extra attached report markdown
    if (extraReportMd.length && extraReportMd != mainTxt)
    {
        doc ~= "\n== Attached Details\n\n";
        foreach (line; extraReportMd.lineSplitter())
        {
            auto t = line.strip;
            if (!t.length)
                doc ~= "\n";
            else if (t.startsWithSafe("### "))
                doc ~= "=== " ~ escTypst(t[4 .. $]) ~ "\n";
            else if (t.startsWithSafe("## "))
                doc ~= "== " ~ escTypst(t[3 .. $]) ~ "\n";
            else if (t.startsWithSafe("# "))
                doc ~= "== " ~ escTypst(t[2 .. $]) ~ "\n";
            else if (t.startsWithSafe("- ") || t.startsWithSafe("* "))
                doc ~= "- " ~ escTypst(t[2 .. $]) ~ "\n";
            else
                doc ~= escTypst(t) ~ "\n";
        }
    }

    // Layer 1 — Activity Log (placed before Ending Boilerplate)
    if (m.activityLog.length)
    {
        doc ~= "\n== Activity Log\n\n";
        foreach (ref item; m.activityLog)
        {
            doc ~= "- [" ~ escTypst(item.kind) ~ "] " ~ escTypst(item.label);
            if (item.durationMs > 0)
                doc ~= " _(" ~ (item.durationMs / 1000.0).to!string ~ "s)_";
            doc ~= "\n";
            if (item.detail.length)
                doc ~= "  " ~ escTypst(item.detail) ~ "\n";
            foreach (ref sub; item.children)
                doc ~= "  - " ~ escTypst(sub.label) ~ "\n";
        }
    }

    // Layer 3 — Ending Boilerplate
    if (m.endingBoilerplate.length)
    {
        doc ~= "\n== Ending Boilerplate & Checks\n\n";
        foreach (ref chk; m.endingBoilerplate)
            doc ~= "- [" ~ escTypst(chk.status) ~ "] " ~ escTypst(chk.label) ~ "\n";
    }

    return doc;
}

private bool startsWithSafe(string s, string p) @safe pure nothrow
{
    return s.length >= p.length && s[0 .. p.length] == p;
}

/// Write `.typ` and compile `.pdf` via `typst` CLI if available.
TypstExportResult exportMessageToTypstPdf(string dataDir, const ref MailMessage m,
    const ref TopicThread topic, const ref SourceConversation conv, string extraReportMd = "") @trusted
{
    TypstExportResult r;
    auto reportsDir = buildPath(dataDir, "reports");
    if (!exists(reportsDir))
        mkdirRecurse(reportsDir);
    auto baseId = m.reportId.length ? m.reportId : m.id;
    r.typPath = buildPath(reportsDir, baseId ~ ".typ");
    r.pdfPath = buildPath(reportsDir, baseId ~ ".pdf");
    auto src = buildTypstSource(m, topic, conv, extraReportMd);
    write(r.typPath, src);
    try
    {
        auto res = execute(["typst", "compile", r.typPath, r.pdfPath], null, Config.suppressConsole);
        if (res.status == 0 && exists(r.pdfPath))
        {
            r.ok = true;
            r.detail = "Compiled Typst PDF: " ~ r.pdfPath;
        }
        else
        {
            r.detail = "typst compile failed: " ~ res.output.strip;
        }
    }
    catch (Exception exc)
    {
        r.detail = "typst executable unavailable (" ~ exc.msg ~ "); saved .typ source at " ~ r.typPath;
    }
    return r;
}

unittest
{
    import std.algorithm : canFind;

    MailMessage m;
    m.id = "msg-typ";
    m.harness = "agy";
    m.subject = "Verify Schema v2";
    m.greeting = "Hi Ryan,";
    m.bodyMarkdown = "All tests passed.\n\n- Layer 1 collapsed before ending checks.";
    m.signature = "- Archivist Mira";
    m.status = MessageStatus.open;
    m.fileChips = [FileChip("schemas/response-layers.schema.json", "response-layers.schema.json", "json", 120, 0)];
    m.activityLog = [ActivityLogItem("Verified catalog syntax", "step", "done", 4000)];
    m.endingBoilerplate = [BoilerplateItem("check-mojibake.mjs --staged passed", "pass")];
    TopicThread t;
    t.title = "Schema design";
    SourceConversation c;
    c.title = "Agent comms";
    c.personaName = "Archivist Mira";

    auto src = buildTypstSource(m, t, c);
    assert(src.canFind("GENT MAIL REPORT"));
    assert(src.canFind("== Activity Log"));
    assert(src.canFind("== Ending Boilerplate & Checks"));
    assert(src.canFind("response-layers.schema.json"));
}
