module gent_mail.email_bridge;

import std.algorithm : startsWith;
import std.file : exists, mkdirRecurse, remove, write;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.process : Config, environment, execute;
import std.string : indexOf, strip;

import gent_mail.config : addressForHarness, GentMailConfig, gentMailDataDir;
import gent_mail.model : defaultHarnesses, harnessDisplayName, MailMessage;
import gent_mail.report_html : escapeHtml;

struct BridgeResult
{
    bool ok;
    bool dryRun;
    string provider;
    string externalId;
    string gmailMessageId;
    string detail;
}

private string scratchEmailDir() @trusted
{
    version (Windows)
    {
        auto base = environment.get("LOCALAPPDATA", "");
        if (base.length)
        {
            auto p = buildPath(base, "AgentWorkspace", "temp", "scratch", "gent-mail");
            if (!exists(p))
                mkdirRecurse(p);
            return p;
        }
    }
    auto p = buildPath(gentMailDataDir(), "outbox");
    if (!exists(p))
        mkdirRecurse(p);
    return p;
}

/// Build concise HTML email body with tweet-like summary, deeplink, report link, and invalidation marker.
string buildFollowupEmailHtml(const ref MailMessage msg) @safe
{
    auto subjEsc = escapeHtml(msg.subject);
    auto sumEsc = escapeHtml(msg.summary.length ? msg.summary : msg.bodyText);
    auto hEsc = escapeHtml(harnessDisplayName(msg.harness));
    auto cidEsc = escapeHtml(msg.conversationId);
    auto idEsc = escapeHtml(msg.id);

    string links = "";
    if (msg.deeplink.length)
        links ~= `<a href="` ~ escapeHtml(msg.deeplink) ~ `" style="display:inline-block;padding:8px 14px;border-radius:8px;background:#2563eb;color:#ffffff;text-decoration:none;font-size:13px;font-weight:600;margin-right:8px;">Open chat</a>`;
    if (msg.reportUrl.length)
        links ~= `<a href="` ~ escapeHtml(msg.reportUrl) ~ `" style="display:inline-block;padding:8px 14px;border-radius:8px;border:1px solid #cbd5e1;color:#0f172a;text-decoration:none;font-size:13px;font-weight:600;">Open HTML report</a>`;

    return `<!doctype html><html><body style="font-family:system-ui,-apple-system,Segoe UI,sans-serif;background:#f8fafc;color:#0f172a;padding:24px;margin:0;">`
        ~ `<div style="max-width:560px;margin:0 auto;background:#ffffff;border:1px solid #e2e8f0;border-radius:12px;padding:20px;">`
        ~ `<div style="font-size:12px;color:#475569;margin-bottom:8px;"><strong>` ~ hEsc ~ `</strong> &middot; ` ~ (msg.needsFollowup ? `Follow-up needed` : `Update`) ~ `</div>`
        ~ `<h2 style="font-size:18px;margin:0 0 10px;">` ~ subjEsc ~ `</h2>`
        ~ `<p style="font-size:15px;line-height:1.5;margin:0 0 16px;">` ~ sumEsc ~ `</p>`
        ~ (links.length ? `<div style="margin:0 0 16px;">` ~ links ~ `</div>` : "")
        ~ `<div style="font-size:11px;color:#64748b;border-top:1px solid #e2e8f0;padding-top:10px;">`
        ~ `Gent-Mail-ID: ` ~ idEsc ~ ` &middot; Gent-Mail-Conversation: ` ~ cidEsc
        ~ `</div></div></body></html>`;
}

string buildFollowupEmailText(const ref MailMessage msg) @safe
{
    string t = harnessDisplayName(msg.harness) ~ " — " ~ msg.subject ~ "\n\n";
    t ~= (msg.summary.length ? msg.summary : msg.bodyText) ~ "\n\n";
    if (msg.deeplink.length)
        t ~= "Chat: " ~ msg.deeplink ~ "\n";
    if (msg.reportUrl.length)
        t ~= "Report: " ~ msg.reportUrl ~ "\n";
    t ~= "\nGent-Mail-ID: " ~ msg.id ~ "\n";
    t ~= "Gent-Mail-Conversation: " ~ msg.conversationId ~ "\n";
    return t;
}

/// Mirror a Gent Mail message to external email (gmail-cli, cloudflare-email, or local-only).
BridgeResult mirrorEmail(const ref GentMailConfig cfg, const ref MailMessage msg, bool dryRun) @trusted
{
    BridgeResult r;
    r.provider = cfg.emailProvider;
    r.dryRun = dryRun;

    if (!cfg.emailMirror || cfg.emailProvider == "local-only" || !cfg.destinationEmail.length)
    {
        r.ok = true;
        r.detail = "Local-only mode (no external email sent).";
        return r;
    }

    auto subject = "[Gent Mail/" ~ msg.harness ~ "] " ~ msg.subject;
    if (dryRun)
    {
        r.ok = true;
        r.detail = format("Dry run (%s): would send '%s' to %s", cfg.emailProvider, subject, cfg.destinationEmail);
        return r;
    }

    if (cfg.emailProvider == "cloudflare-email")
    {
        auto token = environment.get("CLOUDFLARE_API_TOKEN", "");
        auto accountId = environment.get("CLOUDFLARE_ACCOUNT_ID", cfg.cloudflareAccountId);
        if (!token.length || !accountId.length)
        {
            r.detail = "Set CLOUDFLARE_API_TOKEN and CLOUDFLARE_ACCOUNT_ID (or cloudflare-account-id in config.kdl).";
            return r;
        }
        JSONValue payload = JSONValue.emptyObject;
        JSONValue fromObj = JSONValue.emptyObject;
        fromObj["address"] = msg.fromAddr.length ? msg.fromAddr : addressForHarness(cfg, msg.harness);
        fromObj["name"] = harnessDisplayName(msg.harness) ~ " (Gent Mail)";
        payload["from"] = fromObj;
        payload["to"] = JSONValue([JSONValue(cfg.destinationEmail)]);
        payload["subject"] = subject;
        payload["text"] = buildFollowupEmailText(msg);
        payload["html"] = buildFollowupEmailHtml(msg);
        JSONValue headers = JSONValue.emptyObject;
        headers["X-Gent-Mail-Id"] = msg.id;
        headers["X-Gent-Mail-Conversation"] = msg.conversationId;
        payload["headers"] = headers;

        auto res = execute([
            "curl.exe", "-fsS", "-X", "POST",
            "-H", "Authorization: Bearer " ~ token,
            "-H", "Content-Type: application/json",
            "-d", payload.toString(),
            "https://api.cloudflare.com/client/v4/accounts/" ~ accountId ~ "/email/sending/send"
        ], null, Config.suppressConsole);
        if (res.status == 0)
        {
            r.ok = true;
            try
            {
                auto j = parseJSON(res.output);
                if ("result" in j && "message_id" in j["result"])
                    r.externalId = j["result"]["message_id"].str;
            }
            catch (Exception) {}
            r.detail = "Sent via Cloudflare Email Sending.";
        }
        else
        {
            r.detail = "Cloudflare Email Sending failed: " ~ res.output.strip;
        }
        return r;
    }

    if (cfg.emailProvider == "gmail-cli")
    {
        auto bodyFile = buildPath(scratchEmailDir(), msg.id ~ ".html");
        write(bodyFile, buildFollowupEmailHtml(msg));
        scope (exit) { () @trusted nothrow { try { if (exists(bodyFile)) remove(bodyFile); } catch (Exception) {} }(); }

        auto res = execute([
            "gmail", "mutate", "send",
            "--to", cfg.destinationEmail,
            "--subject", subject,
            "--html",
            "--body-file", bodyFile
        ], null, Config.suppressConsole);
        if (res.status == 0)
        {
            r.ok = true;
            r.detail = res.output.strip;
            // Best-effort capture of Gmail message id if printed as JSON or `id: ...`
            try
            {
                auto j = parseJSON(res.output);
                if ("id" in j && j["id"].type == JSONType.string)
                    r.gmailMessageId = j["id"].str;
            }
            catch (Exception) {}
        }
        else
        {
            r.detail = "gmail CLI send failed: " ~ res.output.strip;
        }
        return r;
    }

    r.detail = "Unknown email provider: " ~ cfg.emailProvider;
    return r;
}

/// Trash mirrored email(s) when a follow-up is invalidated or superseded.
BridgeResult trashMirroredEmail(const ref GentMailConfig cfg, const ref MailMessage msg, bool dryRun) @trusted
{
    BridgeResult r;
    r.provider = cfg.emailProvider;
    r.dryRun = dryRun;

    if (!cfg.autoDeleteEmailOnInvalidate && !dryRun)
    {
        r.ok = true;
        r.detail = "auto-delete-email-on-invalidate disabled.";
        return r;
    }
    if (dryRun)
    {
        r.ok = true;
        r.detail = format("Dry run: would trash mirrored email for %s (gmailId=%s, conv=%s)",
            msg.id, msg.gmailMessageId.length ? msg.gmailMessageId : "search", msg.conversationId);
        return r;
    }
    if (msg.gmailMessageId.length)
    {
        auto res = execute(["gmail", "mutate", "trash", msg.gmailMessageId], null, Config.suppressConsole);
        r.ok = res.status == 0;
        r.detail = res.status == 0 ? ("Trashed Gmail message " ~ msg.gmailMessageId) : res.output.strip;
        return r;
    }
    if (msg.conversationId.length && cfg.emailProvider == "gmail-cli")
    {
        auto srch = execute(["gmail", "readonly", "search", msg.conversationId, "--max", "5", "--json"],
            null, Config.suppressConsole);
        if (srch.status != 0)
        {
            r.detail = "Gmail search failed: " ~ srch.output.strip;
            return r;
        }
        int trashed = 0;
        try
        {
            auto j = parseJSON(srch.output);
            if (j.type == JSONType.array)
            {
                foreach (item; j.array)
                {
                    if ("id" in item && item["id"].type == JSONType.string)
                    {
                        auto gid = item["id"].str;
                        auto tr = execute(["gmail", "mutate", "trash", gid], null, Config.suppressConsole);
                        if (tr.status == 0)
                            trashed++;
                    }
                }
            }
        }
        catch (Exception) {}
        r.ok = true;
        r.detail = format("Trashed %d matching Gmail message(s) for conversation %s.", trashed, msg.conversationId);
        return r;
    }
    r.ok = true;
    r.detail = "No external Gmail message id recorded.";
    return r;
}

/// Format an RFC-5322 reply envelope for `agent-bus deliver-email`.
string buildReplyEnvelope(const ref GentMailConfig cfg, const ref MailMessage parentMsg, string replyText) @safe
{
    auto fromAddr = cfg.destinationEmail.length ? cfg.destinationEmail : ("user@" ~ cfg.domain);
    auto toAddr = parentMsg.fromAddr.length ? parentMsg.fromAddr : addressForHarness(cfg, parentMsg.harness);
    auto subj = parentMsg.subject.startsWith("Re:") ? parentMsg.subject : ("Re: " ~ parentMsg.subject);

    string env = "From: " ~ fromAddr ~ "\n";
    env ~= "To: " ~ toAddr ~ "\n";
    env ~= "Subject: " ~ subj ~ "\n";
    if (parentMsg.externalMessageId.length)
        env ~= "In-Reply-To: " ~ parentMsg.externalMessageId ~ "\n";
    if (parentMsg.conversationId.length)
    {
        env ~= "X-Gent-Mail-Conversation: " ~ parentMsg.conversationId ~ "\n";
        env ~= "X-Gent-Mail-Chat-Id: " ~ parentMsg.conversationId ~ "\n";
    }
    if (parentMsg.sourceConversationId.length)
        env ~= "X-Gent-Mail-Source-Conversation: " ~ parentMsg.sourceConversationId ~ "\n";
    if (parentMsg.topicId.length)
        env ~= "X-Gent-Mail-Topic: " ~ parentMsg.topicId ~ "\n";
    if (parentMsg.referencedTopicIds.length)
    {
        import std.array : join;
        env ~= "X-Gent-Mail-Referenced-Topics: " ~ parentMsg.referencedTopicIds.join(",") ~ "\n";
    }
    if (parentMsg.harness.length)
        env ~= "X-Gent-Mail-Harness: " ~ parentMsg.harness ~ "\n";
    if (parentMsg.deeplink.length)
        env ~= "X-Gent-Mail-Deeplink: " ~ parentMsg.deeplink ~ "\n";
    if (parentMsg.reportUrl.length)
        env ~= "X-Gent-Mail-Report-Url: " ~ parentMsg.reportUrl ~ "\n";
    env ~= "\n" ~ replyText.strip ~ "\n";
    return env;
}

/// Deliver a reply as a disclosed email envelope via `agent-bus deliver-email`.
BridgeResult deliverReplyViaAgentBus(const ref GentMailConfig cfg, const ref MailMessage parentMsg,
    string replyText, bool dryRun) @trusted
{
    BridgeResult r;
    r.provider = "agent-bus";
    r.dryRun = dryRun;

    auto emlPath = buildPath(scratchEmailDir(), "reply-" ~ parentMsg.id ~ ".eml");
    write(emlPath, buildReplyEnvelope(cfg, parentMsg, replyText));

    auto busExe = cfg.agentBusExe.length ? cfg.agentBusExe : "agent-bus";
    string[] argv = [busExe];
    if (cfg.agentBusProfilesDir.length)
        argv ~= ["--profiles", cfg.agentBusProfilesDir];
    argv ~= ["deliver-email", "--email-file", emlPath];
    argv ~= dryRun ? "--dry-run" : "--run";

    auto res = execute(argv, null, Config.suppressConsole);
    r.ok = res.status == 0;
    r.detail = res.output.strip;
    return r;
}

unittest
{
    import std.algorithm : canFind;

    GentMailConfig cfg;
    cfg.domain = "example.org";
    cfg.destinationEmail = "me@example.com";
    cfg.harnesses = defaultHarnesses("example.org");

    MailMessage m;
    m.id = "msg-1";
    m.conversationId = "conv-77";
    m.harness = "cursor";
    m.fromAddr = "cursor@example.org";
    m.subject = "Check PR";
    m.summary = "Tests pass; ready to merge.";
    m.needsFollowup = true;
    m.deeplink = "cursor://chat/conv-77";
    m.reportUrl = "http://127.0.0.1:47821/reports/rpt-1.html";

    auto html = buildFollowupEmailHtml(m);
    assert(html.canFind("Gent-Mail-Conversation: conv-77"));
    assert(html.canFind("Open HTML report"));

    auto eml = buildReplyEnvelope(cfg, m, "Ship it!");
    assert(eml.canFind("To: cursor@example.org"));
    assert(eml.canFind("Subject: Re: Check PR"));
    assert(eml.canFind("X-Gent-Mail-Conversation: conv-77"));
    assert(eml.canFind("Ship it!"));

    auto dry = mirrorEmail(cfg, m, true);
    assert(dry.ok && dry.dryRun);
}
