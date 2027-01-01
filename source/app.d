/// FreeCLI entrypoint for Gent Mail (`status`, `dns`, `report`, `send`, `list`, `read`, `reply`, `invalidate`, `serve`, `gui`).
module app;

import tgc.gcobj;

import std.algorithm : startsWith;
import std.conv : to;
import std.file : exists, readText;
import std.json : JSONValue;
import std.path : buildPath;
import std.stdio : stderr, stdout, writefln, writeln;
import std.string : indexOf, strip, toLower;

import prohelp.config : InterceptConfig;
import prohelp.intercept : interceptHelp;

import gent_mail;
import gent_mail.console_attach : attachParentConsoleIfAny;
import gent_mail.gui : dumpVisualShots, launchGui, runSelfTest;
import dui.cli_launch : CliLaunchSpec;
import dui.window.cli_launch_window : runCliWithLaunchWindow, runServiceWithLaunchWindow;

private immutable string embeddedHelpKdl = import("help.kdl");

private string flagValue(string[] args, string name, string fallback = "") @safe
{
    auto eqPrefix = name ~ "=";
    for (size_t i = 0; i < args.length; i++)
    {
        if (args[i].startsWith(eqPrefix))
            return args[i][eqPrefix.length .. $];
        if (args[i] == name && i + 1 < args.length)
            return args[i + 1];
    }
    return fallback;
}

private bool hasFlag(string[] args, string name) @safe
{
    foreach (a; args)
        if (a == name)
            return true;
    return false;
}

private MailStore openStore(ref GentMailConfig cfg, out string dataDir) @trusted
{
    dataDir = gentMailDataDir();
    auto dbPath = buildPath(dataDir, "mailbox.db");
    auto store = new MailStore(dbPath);
    store.seedHarnesses(cfg.harnesses);
    return store;
}

int main(string[] args)
{
    attachParentConsoleIfAny();
    if (args.length <= 1)
        return launchGui();
    if (args[1] == "gui")
        return launchGui();

    CliLaunchSpec spec;
    spec.toolName = "Gent Mail";
    spec.designatedGuiTitle = "Gent Mail";
    if (args[1] == "serve")
        return runServiceWithLaunchWindow(spec, () => runGentMailCli(args));
    return runCliWithLaunchWindow(spec, () => runGentMailCli(args));
}

int runGentMailCli(string[] args)
{
    attachParentConsoleIfAny();
    scope (exit)
    {
        () @trusted nothrow {
            try { stdout.flush(); } catch (Exception) {}
            try { stderr.flush(); } catch (Exception) {}
        }();
    }

    if (args.length <= 1)
        return launchGui();

    if (args[1] == "--version" || args[1] == "-V")
    {
        writefln("%s %s", appName, gentMailVersion);
        return 0;
    }
    if (args[1] == "--self-test")
        return runSelfTest();
    if (args[1].startsWith("--dump-shots="))
        return dumpVisualShots(args[1]["--dump-shots=".length .. $]);

    auto helpCfg = InterceptConfig.fromContent(embeddedHelpKdl, "help.kdl").withVersion(gentMailVersion);
    auto helpRes = interceptHelp(args, helpCfg);
    if (helpRes.consumed)
        return helpRes.exitCode;

    auto cmd = args[1].strip.toLower;
    auto rest = args.length > 2 ? args[2 .. $] : [];
    auto cfg = loadConfig();

    try
    {
        switch (cmd)
        {
        case "gui":
            return launchGui();

        case "status":
            {
                string dataDir;
                auto store = openStore(cfg, dataDir);
                scope (exit) store.close();
                auto c = store.counts();
                if (hasFlag(rest, "--json"))
                {
                    JSONValue j = countsToJson(c);
                    j["version"] = gentMailVersion;
                    j["domain"] = cfg.domain;
                    j["destinationEmail"] = cfg.destinationEmail;
                    j["emailProvider"] = cfg.emailProvider;
                    j["dnsProvider"] = cfg.dnsProvider;
                    j["serverUrl"] = "http://" ~ cfg.listenHost ~ ":" ~ cfg.listenPort.to!string;
                    j["dataDir"] = dataDir;
                    writeln(j.toPrettyString());
                }
                else
                {
                    writefln("Gent Mail %s", gentMailVersion);
                    writefln("  Domain       : %s (%s)", cfg.domain, cfg.dnsProvider);
                    writefln("  Destination  : %s (%s)", cfg.destinationEmail.length ? cfg.destinationEmail : "(unset)", cfg.emailProvider);
                    writefln("  Server URL   : http://%s:%d", cfg.listenHost, cfg.listenPort);
                    writefln("  Messages     : %d total | %d follow-ups | %d replied | %d invalidated",
                        c.total, c.needsFollowup, c.replied, c.invalidated);
                }
                return 0;
            }

        case "dns":
            {
                auto sub = rest.length && !rest[0].startsWith("-") ? rest[0].toLower : "plan";
                auto subRest = rest.length && !rest[0].startsWith("-") ? rest[1 .. $] : rest;
                bool asJson = hasFlag(subRest, "--json");
                bool dryRun = hasFlag(subRest, "--dry-run");
                if (sub == "plan")
                {
                    auto plan = buildDnsPlan(cfg.domain, cfg.destinationEmail, cfg.dnsProvider, cfg.harnesses);
                    if (asJson)
                        writeln(dnsPlanToJson(plan).toPrettyString());
                    else
                    {
                        writefln("DNS Plan for %s (%s, catch-all=disabled)", plan.domain, plan.provider);
                        foreach (ref r; plan.records)
                            writefln("  %-4s %-24s %s%s", r.type, r.name, r.value,
                                r.priority >= 0 ? (" (prio " ~ r.priority.to!string ~ ")") : "");
                        writeln("Routing rules:");
                        foreach (ref rr; plan.routingRules)
                            writefln("  %-32s -> %s", rr.fromAddress, rr.forwardTo);
                    }
                    return 0;
                }
                if (sub == "check")
                {
                    auto chk = checkCloudflareDns(cfg.domain, cfg.cloudflareZoneId, cfg.harnesses);
                    if (asJson)
                    {
                        JSONValue j = JSONValue.emptyObject;
                        j["ok"] = chk.ok;
                        j["catchAllEnabled"] = chk.catchAllEnabled;
                        j["configuredCount"] = cast(int) chk.configuredAddresses.length;
                        j["missingCount"] = cast(int) chk.missingAddresses.length;
                        j["message"] = chk.message;
                        writeln(j.toPrettyString());
                    }
                    else
                        writeln(chk.message);
                    return chk.ok ? 0 : 1;
                }
                if (sub == "apply")
                {
                    auto ap = applyCloudflareRouting(cfg.domain, cfg.destinationEmail, cfg.cloudflareZoneId, cfg.harnesses, dryRun);
                    if (asJson)
                    {
                        JSONValue j = JSONValue.emptyObject;
                        j["ok"] = ap.ok;
                        j["dryRun"] = ap.dryRun;
                        j["message"] = ap.message;
                        writeln(j.toPrettyString());
                    }
                    else
                        writeln(ap.message);
                    return ap.ok ? 0 : 1;
                }
                stderr.writefln("Unknown dns subcommand '%s'. Use plan, check, or apply.", sub);
                return 2;
            }

        case "report":
            {
                auto subRest = rest.length && rest[0] == "create" ? rest[1 .. $] : rest;
                auto title = flagValue(subRest, "--title", "Gent Mail Report");
                auto mdFile = flagValue(subRest, "--md-file");
                auto htmlFile = flagValue(subRest, "--html-file");
                auto harness = normalizeHarnessId(flagValue(subRest, "--harness", "agy"));
                auto cid = flagValue(subRest, "--conversation");
                auto dl = flagValue(subRest, "--deeplink");
                bool isHtml = htmlFile.length > 0;
                string srcText;
                if (htmlFile.length && exists(htmlFile))
                    srcText = readText(htmlFile);
                else if (mdFile.length && exists(mdFile))
                    srcText = readText(mdFile);
                else
                {
                    stderr.writeln("Provide --md-file <path> or --html-file <path>.");
                    return 2;
                }
                string dataDir;
                auto store = openStore(cfg, dataDir);
                scope (exit) store.close();
                ReportMeta meta;
                meta.title = title;
                meta.harness = harness;
                meta.conversationId = cid;
                meta.deeplink = dl;
                auto rpt = writeReportToDisk(dataDir, cfg.listenHost, cfg.listenPort, meta, srcText, isHtml);
                store.insertReport(rpt.id, title, harness, cid, dl, rpt.diskPath, rpt.httpUrl);
                if (hasFlag(subRest, "--json"))
                {
                    JSONValue j = JSONValue.emptyObject;
                    j["id"] = rpt.id;
                    j["diskPath"] = rpt.diskPath;
                    j["url"] = rpt.httpUrl;
                    writeln(j.toPrettyString());
                }
                else
                    writefln("Report %s created: %s (%s)", rpt.id, rpt.httpUrl, rpt.diskPath);
                return 0;
            }

        case "send":
            {
                string dataDir;
                auto store = openStore(cfg, dataDir);
                scope (exit) store.close();
                MailMessage m;
                m.harness = normalizeHarnessId(flagValue(rest, "--harness", "agy"));
                m.subject = flagValue(rest, "--subject", "Follow-up");
                m.summary = flagValue(rest, "--summary");
                m.bodyText = flagValue(rest, "--body", m.summary);
                m.bodyMarkdown = m.bodyText;
                m.greeting = flagValue(rest, "--greeting");
                m.signature = flagValue(rest, "--signature");
                m.conversationId = flagValue(rest, "--conversation");
                m.sourceConversationId = flagValue(rest, "--source-conversation", m.conversationId);
                m.topicId = flagValue(rest, "--topic");
                auto topicTitle = flagValue(rest, "--topic-title");
                auto cardImage = flagValue(rest, "--card-image");
                auto refTopic = flagValue(rest, "--ref-topic");
                if (refTopic.length)
                    m.referencedTopicIds ~= refTopic;
                auto layersPath = flagValue(rest, "--layers-json");
                if (layersPath.length && exists(layersPath))
                    applyLayersJson(m, readText(layersPath));
                m.deeplink = flagValue(rest, "--deeplink");
                m.fromAddr = addressForHarness(cfg, m.harness);
                m.toAddr = cfg.destinationEmail;
                m.needsFollowup = hasFlag(rest, "--needs-followup");
                m.status = m.needsFollowup ? MessageStatus.needsFollowup : MessageStatus.open;

                auto mdFile = flagValue(rest, "--report-md");
                auto htmlFile = flagValue(rest, "--report-html");
                if (mdFile.length && exists(mdFile))
                {
                    auto mdContent = readText(mdFile);
                    if (!m.bodyText.length)
                        m.bodyText = mdContent;
                    ReportMeta meta;
                    meta.title = m.subject;
                    meta.harness = m.harness;
                    meta.conversationId = m.conversationId;
                    meta.deeplink = m.deeplink;
                    meta.status = m.status;
                    auto rpt = writeReportToDisk(dataDir, cfg.listenHost, cfg.listenPort, meta, mdContent, false);
                    m.reportId = rpt.id;
                    m.reportPath = rpt.diskPath;
                    m.reportUrl = rpt.httpUrl;
                    store.insertReport(rpt.id, m.subject, m.harness, m.conversationId, m.deeplink, rpt.diskPath, rpt.httpUrl);
                }
                else if (htmlFile.length && exists(htmlFile))
                {
                    ReportMeta meta;
                    meta.title = m.subject;
                    meta.harness = m.harness;
                    meta.conversationId = m.conversationId;
                    meta.deeplink = m.deeplink;
                    meta.status = m.status;
                    auto rpt = writeReportToDisk(dataDir, cfg.listenHost, cfg.listenPort, meta, readText(htmlFile), true);
                    m.reportId = rpt.id;
                    m.reportPath = rpt.diskPath;
                    m.reportUrl = rpt.httpUrl;
                    store.insertReport(rpt.id, m.subject, m.harness, m.conversationId, m.deeplink, rpt.diskPath, rpt.httpUrl);
                }

                m = store.insertMessage(m, topicTitle, cardImage);
                if (hasFlag(rest, "--typst-pdf"))
                {
                    import gent_mail.typst_export : exportMessageToTypstPdf;
                    TopicThread tt; store.getTopic(m.topicId, tt);
                    SourceConversation sc; store.getSourceConversation(m.sourceConversationId, sc);
                    auto tr = exportMessageToTypstPdf(dataDir, m, tt, sc);
                    if (tr.ok)
                    {
                        store.updateTypstPdfPath(m.id, tr.pdfPath);
                        m.typstPdfPath = tr.pdfPath;
                    }
                }
                BridgeResult br;
                if (!hasFlag(rest, "--no-email"))
                {
                    br = mirrorEmail(cfg, m, hasFlag(rest, "--dry-run"));
                    if (br.gmailMessageId.length || br.externalId.length)
                        store.updateGmailId(m.id, br.gmailMessageId, br.externalId);
                }
                else
                {
                    br.ok = true;
                    br.detail = "Skipped email mirror (--no-email).";
                }
                if (hasFlag(rest, "--json"))
                {
                    JSONValue j = messageToJson(m);
                    j["emailOk"] = br.ok;
                    j["emailDetail"] = br.detail;
                    writeln(j.toPrettyString());
                }
                else
                    writefln("Stored %s (%s) report=%s email=%s",
                        m.id, m.status, m.reportUrl.length ? m.reportUrl : "none", br.detail);
                return 0;
            }

        case "list":
            {
                string dataDir;
                auto store = openStore(cfg, dataDir);
                scope (exit) store.close();
                MailFilter f;
                f.status = flagValue(rest, "--status");
                f.harness = normalizeHarnessId(flagValue(rest, "--harness"));
                try { f.limit = flagValue(rest, "--limit", "50").to!int; } catch (Exception) {}
                auto list = store.listMessages(f);
                if (hasFlag(rest, "--json"))
                {
                    JSONValue[] arr;
                    foreach (ref m; list)
                        arr ~= messageToJson(m);
                    JSONValue j = JSONValue.emptyObject;
                    j["messages"] = JSONValue(arr);
                    writeln(j.toPrettyString());
                }
                else
                {
                    foreach (ref m; list)
                        writefln("[%s] %-14s %-12s %s", m.id, m.status, m.harness, m.subject);
                }
                return 0;
            }

        case "read":
            {
                if (!rest.length)
                {
                    stderr.writeln("Usage: gent-mail read <message-id>");
                    return 2;
                }
                string dataDir;
                auto store = openStore(cfg, dataDir);
                scope (exit) store.close();
                MailMessage m;
                if (!store.getMessage(rest[0], m))
                {
                    stderr.writefln("Message '%s' not found.", rest[0]);
                    return 1;
                }
                store.markRead(m.id);
                if (hasFlag(rest, "--json"))
                    writeln(messageToJson(m).toPrettyString());
                else
                {
                    writefln("%s [%s]", m.subject, m.status);
                    writefln("From: %s | Conv: %s", m.fromAddr, m.conversationId);
                    if (m.deeplink.length) writefln("Chat: %s", m.deeplink);
                    if (m.reportUrl.length) writefln("Report: %s", m.reportUrl);
                    writeln();
                    writeln(m.summary.length ? m.summary : m.bodyText);
                }
                return 0;
            }

        case "reply":
            {
                if (!rest.length)
                {
                    stderr.writeln("Usage: gent-mail reply <message-id> --text \"...\" [--dry-run]");
                    return 2;
                }
                auto text = flagValue(rest, "--text");
                if (!text.length)
                {
                    stderr.writeln("Missing --text.");
                    return 2;
                }
                string dataDir;
                auto store = openStore(cfg, dataDir);
                scope (exit) store.close();
                MailMessage m;
                if (!store.getMessage(rest[0], m))
                {
                    stderr.writefln("Message '%s' not found.", rest[0]);
                    return 1;
                }
                bool dryRun = hasFlag(rest, "--dry-run");
                auto br = deliverReplyViaAgentBus(cfg, m, text, dryRun);
                store.recordReply(m.id, text, br.ok && !dryRun);
                if (hasFlag(rest, "--json"))
                {
                    JSONValue j = JSONValue.emptyObject;
                    j["ok"] = br.ok;
                    j["dryRun"] = dryRun;
                    j["detail"] = br.detail;
                    writeln(j.toPrettyString());
                }
                else
                    writeln(br.detail);
                return br.ok ? 0 : 1;
            }

        case "invalidate":
            {
                auto cid = flagValue(rest, "--conversation");
                auto mid = flagValue(rest, "--id");
                auto reason = flagValue(rest, "--reason", "Resolved in subsequent chat");
                bool delEmail = hasFlag(rest, "--delete-email");
                bool dryRun = hasFlag(rest, "--dry-run");
                if (!cid.length && !mid.length)
                {
                    stderr.writeln("Provide --conversation <id> or --id <msgId>.");
                    return 2;
                }
                string dataDir;
                auto store = openStore(cfg, dataDir);
                scope (exit) store.close();
                MailMessage[] affected;
                if (cid.length)
                    affected = store.invalidateConversation(cid, reason);
                else
                {
                    MailMessage one;
                    if (store.invalidateMessage(mid, reason, one))
                        affected ~= one;
                }
                int cleaned = 0;
                if (delEmail)
                {
                    foreach (ref m; affected)
                    {
                        auto r = trashMirroredEmail(cfg, m, dryRun);
                        if (r.ok) cleaned++;
                    }
                }
                if (hasFlag(rest, "--json"))
                {
                    JSONValue j = JSONValue.emptyObject;
                    j["ok"] = true;
                    j["invalidatedCount"] = cast(int) affected.length;
                    j["emailCleanupCount"] = cleaned;
                    j["dryRun"] = dryRun;
                    writeln(j.toPrettyString());
                }
                else
                    writefln("Invalidated %d message(s); email cleanup attempted on %d.", affected.length, cleaned);
                return 0;
            }

        case "topics":
            {
                string dataDir;
                auto store = openStore(cfg, dataDir);
                scope (exit) store.close();
                auto sub = rest.length && !rest[0].startsWith("-") ? rest[0].toLower : "list";
                auto subRest = rest.length && !rest[0].startsWith("-") ? rest[1 .. $] : rest;
                if (sub == "list")
                {
                    auto list = store.listTopics(flagValue(subRest, "--conversation"),
                        flagValue(subRest, "--status"), normalizeHarnessId(flagValue(subRest, "--harness")),
                        flagValue(subRest, "--search"));
                    if (hasFlag(subRest, "--json"))
                    {
                        JSONValue[] arr;
                        foreach (ref t; list) arr ~= topicToJson(t);
                        JSONValue j = JSONValue.emptyObject;
                        j["topics"] = JSONValue(arr);
                        writeln(j.toPrettyString());
                    }
                    else
                        foreach (ref t; list)
                            writefln("[%s] (%d msg) %s", t.id, t.messageCount, t.title);
                    return 0;
                }
                if (sub == "merge")
                {
                    auto fromId = flagValue(subRest, "--from");
                    auto intoId = flagValue(subRest, "--into");
                    if (!store.mergeTopics(fromId, intoId))
                    {
                        stderr.writeln("Could not merge topics. Pass --from <id> --into <id>.");
                        return 1;
                    }
                    writefln("Merged %s -> %s", fromId, intoId);
                    return 0;
                }
                if (sub == "rename")
                {
                    auto tid = flagValue(subRest, "--id");
                    auto title = flagValue(subRest, "--title");
                    if (!tid.length || !title.length) { stderr.writeln("Pass --id and --title."); return 2; }
                    store.renameTopic(tid, title);
                    writefln("Renamed %s -> %s", tid, title);
                    return 0;
                }
                if (sub == "persona")
                {
                    auto cid = flagValue(subRest, "--conversation");
                    if (!cid.length) { stderr.writeln("Pass --conversation <id>."); return 2; }
                    if (hasFlag(subRest, "--randomize"))
                    {
                        auto sc = store.randomizePersona(cid);
                        writefln("%s -> %s (%s)", cid, sc.personaName, sc.personaArchetype);
                        return 0;
                    }
                    SourceConversation sc;
                    if (!store.getSourceConversation(cid, sc)) sc = store.ensureSourceConversation(cid, "agy");
                    store.updatePersona(cid,
                        flagValue(subRest, "--name", sc.personaName),
                        flagValue(subRest, "--archetype", sc.personaArchetype),
                        flagValue(subRest, "--icon", sc.personaIcon),
                        flagValue(subRest, "--accent", sc.personaAccent),
                        flagValue(subRest, "--tagline", sc.personaTagline),
                        flagValue(subRest, "--tone", sc.personaTonePrompt));
                    writefln("Updated persona for %s", cid);
                    return 0;
                }
                stderr.writeln("Unknown topics subcommand. Use list, merge, rename, or persona.");
                return 2;
            }

        case "compose":
            {
                string dataDir;
                auto store = openStore(cfg, dataDir);
                scope (exit) store.close();
                MailMessage m;
                m.senderRole = "user";
                m.harness = normalizeHarnessId(flagValue(rest, "--harness", "agy"));
                m.sourceConversationId = flagValue(rest, "--conversation", "conv-general");
                m.conversationId = m.sourceConversationId;
                m.subject = flagValue(rest, "--subject", "New topic");
                m.bodyText = flagValue(rest, "--body");
                m.bodyMarkdown = m.bodyText;
                m.summary = m.bodyText.length > 140 ? m.bodyText[0 .. 140] : m.bodyText;
                m.fromAddr = cfg.destinationEmail.length ? cfg.destinationEmail : ("user@" ~ cfg.domain);
                m.toAddr = addressForHarness(cfg, m.harness);
                auto rt = flagValue(rest, "--ref-topic");
                if (rt.length) m.referencedTopicIds ~= rt;
                m.status = MessageStatus.open;
                m = store.insertMessage(m, m.subject);
                if (hasFlag(rest, "--json")) writeln(messageToJson(m).toPrettyString());
                else writefln("Composed topic %s (%s)", m.topicId, m.subject);
                return 0;
            }

        case "serve":
            {
                auto listen = flagValue(rest, "--listen", cfg.listenHost ~ ":" ~ cfg.listenPort.to!string);
                string host = cfg.listenHost;
                ushort port = cfg.listenPort;
                auto colon = listen.indexOf(':');
                if (colon > 0)
                {
                    host = listen[0 .. colon];
                    port = listen[colon + 1 .. $].to!ushort;
                }
                else if (listen.length)
                {
                    try port = listen.to!ushort; catch (Exception) { host = listen; }
                }
                cfg.listenHost = host;
                cfg.listenPort = port;
                string dataDir;
                auto store = openStore(cfg, dataDir);
                scope (exit) store.close();
                writefln("Gent Mail listening on http://%s:%d", host, port);
                stdout.flush();
                runServer(cfg, store, dataDir, host, port);
                return 0;
            }

        default:
            stderr.writefln("Unknown command '%s'. Run `gent-mail ?` for help.", cmd);
            return 2;
        }
    }
    catch (Exception exc)
    {
        stderr.writefln("gent-mail error: %s", exc.msg);
        return 1;
    }
}
