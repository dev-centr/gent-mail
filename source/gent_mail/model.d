module gent_mail.model;

import std.json : JSONValue;

enum MessageStatus : string
{
    needsFollowup = "needs_followup",
    open = "open",
    replied = "replied",
    invalidated = "invalidated",
    archived = "archived",
}

struct HarnessAddress
{
    string id;
    string displayName;
    string localPart;
    string address;
    bool enabled = true;
}

struct MailMessage
{
    string id;
    string conversationId;
    string harness;
    string fromAddr;
    string toAddr;
    string subject;
    string summary;
    string bodyText;
    string deeplink;
    string reportId;
    string reportPath;
    string reportUrl;
    string status = MessageStatus.open;
    bool needsFollowup;
    string invalidatedBy;
    string invalidatedReason;
    string externalMessageId;
    string gmailMessageId;
    string inReplyTo;
    string replyText;
    bool deliveredViaBus;
    string createdAt;
    string updatedAt;
}

struct DnsRecordSpec
{
    string type;
    string name;
    string value;
    int priority = -1;
    string purpose;
    bool required = true;
}

struct DnsRoutingRuleSpec
{
    string name;
    string harness;
    string fromAddress;
    string forwardTo;
    bool enabled = true;
}

struct DnsPlan
{
    string domain;
    string destinationEmail;
    string provider;
    bool catchAllEnabled = false;
    DnsRecordSpec[] records;
    DnsRoutingRuleSpec[] routingRules;
    string[] notes;
}

struct ReportSection
{
    string kind; // "h1", "h2", "h3", "p", "code", "quote", "list", "table"
    string text;
    string[] items;
    string[][] rows;
}

struct WhatsNewItem
{
    string icon;
    string title;
    string body;
    string settingTarget;
    string actionLabel;
}

struct WhatsNewRelease
{
    string versionText;
    string summary;
    string fullNotesHost;
    string fullNotesUrl;
    WhatsNewItem[] items;
}

struct MailFilter
{
    string status;
    string harness;
    string search;
    bool onlyFollowups;
    bool includeInvalidated = true;
    int limit = 100;
}

struct MailboxCounts
{
    int total;
    int needsFollowup;
    int open;
    int replied;
    int invalidated;
    int archived;
    int[string] byHarness;
}

JSONValue messageToJson(const ref MailMessage m) @safe
{
    JSONValue j = JSONValue.emptyObject;
    j["id"] = m.id;
    j["conversationId"] = m.conversationId;
    j["harness"] = m.harness;
    j["fromAddr"] = m.fromAddr;
    j["toAddr"] = m.toAddr;
    j["subject"] = m.subject;
    j["summary"] = m.summary;
    j["bodyText"] = m.bodyText;
    j["deeplink"] = m.deeplink;
    j["reportId"] = m.reportId;
    j["reportPath"] = m.reportPath;
    j["reportUrl"] = m.reportUrl;
    j["status"] = m.status;
    j["needsFollowup"] = m.needsFollowup;
    j["invalidatedBy"] = m.invalidatedBy;
    j["invalidatedReason"] = m.invalidatedReason;
    j["externalMessageId"] = m.externalMessageId;
    j["gmailMessageId"] = m.gmailMessageId;
    j["inReplyTo"] = m.inReplyTo;
    j["replyText"] = m.replyText;
    j["deliveredViaBus"] = m.deliveredViaBus;
    j["createdAt"] = m.createdAt;
    j["updatedAt"] = m.updatedAt;
    return j;
}

JSONValue harnessToJson(const ref HarnessAddress h) @safe
{
    JSONValue j = JSONValue.emptyObject;
    j["id"] = h.id;
    j["displayName"] = h.displayName;
    j["localPart"] = h.localPart;
    j["address"] = h.address;
    j["enabled"] = h.enabled;
    return j;
}

JSONValue countsToJson(const ref MailboxCounts c) @safe
{
    JSONValue j = JSONValue.emptyObject;
    j["total"] = c.total;
    j["needsFollowup"] = c.needsFollowup;
    j["open"] = c.open;
    j["replied"] = c.replied;
    j["invalidated"] = c.invalidated;
    j["archived"] = c.archived;
    JSONValue bh = JSONValue.emptyObject;
    foreach (k, v; c.byHarness)
        bh[k] = v;
    j["byHarness"] = bh;
    return j;
}

JSONValue dnsPlanToJson(const ref DnsPlan plan) @safe
{
    JSONValue j = JSONValue.emptyObject;
    j["domain"] = plan.domain;
    j["destinationEmail"] = plan.destinationEmail;
    j["provider"] = plan.provider;
    j["catchAllEnabled"] = plan.catchAllEnabled;
    JSONValue[] recs;
    foreach (ref r; plan.records)
    {
        JSONValue rj = JSONValue.emptyObject;
        rj["type"] = r.type;
        rj["name"] = r.name;
        rj["value"] = r.value;
        if (r.priority >= 0)
            rj["priority"] = r.priority;
        rj["purpose"] = r.purpose;
        rj["required"] = r.required;
        recs ~= rj;
    }
    j["records"] = JSONValue(recs);
    JSONValue[] rules;
    foreach (ref rr; plan.routingRules)
    {
        JSONValue rj = JSONValue.emptyObject;
        rj["name"] = rr.name;
        rj["harness"] = rr.harness;
        rj["fromAddress"] = rr.fromAddress;
        rj["forwardTo"] = rr.forwardTo;
        rj["enabled"] = rr.enabled;
        rules ~= rj;
    }
    j["routingRules"] = JSONValue(rules);
    JSONValue[] notes;
    foreach (n; plan.notes)
        notes ~= JSONValue(n);
    j["notes"] = JSONValue(notes);
    return j;
}

string harnessDisplayName(string id) @safe pure
{
    switch (id)
    {
    case "agy":
    case "antigravity":
        return "Antigravity";
    case "cursor":
        return "Cursor";
    case "claude":
        return "Claude";
    case "codex":
        return "Codex";
    case "grok":
        return "Grok";
    case "harness":
        return "DevCentr Harness";
    case "hermes":
        return "Hermes";
    case "gent-mail":
        return "Gent Mail Hub";
    default:
        return id.length ? id : "Agent";
    }
}

string normalizeHarnessId(string raw) @safe pure
{
    import std.string : strip, toLower;
    auto s = raw.strip.toLower;
    if (s == "antigravity")
        return "agy";
    if (s == "devcentr-harness")
        return "harness";
    return s;
}

HarnessAddress[] defaultHarnesses(string domain) @safe pure
{
    auto d = domain.length ? domain : "gent.local";
    return [
        HarnessAddress("gent-mail", "Gent Mail Hub", "gent-mail", "gent-mail@" ~ d, true),
        HarnessAddress("agy", "Antigravity", "antigravity", "antigravity@" ~ d, true),
        HarnessAddress("cursor", "Cursor", "cursor", "cursor@" ~ d, true),
        HarnessAddress("claude", "Claude", "claude", "claude@" ~ d, true),
        HarnessAddress("codex", "Codex", "codex", "codex@" ~ d, true),
        HarnessAddress("grok", "Grok", "grok", "grok@" ~ d, true),
        HarnessAddress("harness", "DevCentr Harness", "harness", "harness@" ~ d, true),
        HarnessAddress("hermes", "Hermes", "hermes", "hermes@" ~ d, true),
    ];
}
