module gent_mail.model;

import std.json : JSONType, JSONValue, parseJSON;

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

/// Antigravity-style inline file/diff chip attached to a message or Activity Log step.
struct FileChip
{
    string path;
    string label;
    string kind = "code"; // "md" | "json" | "code" | "config" | "doc" | "other"
    int added;
    int removed;
    int lineStart;
    int lineEnd;
}

/// Layer 1: Preparation, short-wait in-progress steps, or applied tribal-knowledge rules.
/// Placed inside the collapsible "Activity Log" expander at the end of the email,
/// right BEFORE Ending Boilerplate.
struct ActivityLogItem
{
    string label;
    string kind = "step"; // "prep" | "step" | "rule" | "tool"
    string status = "done"; // "done" | "skipped" | "note" | "warn"
    long durationMs;
    string detail;
    ActivityLogItem[] children;
    FileChip[] fileChips;
}

/// Layer 3: Post-run verification and hygiene checks.
struct BoilerplateItem
{
    string label;
    string status = "pass"; // "pass" | "warn" | "info"
    string detail;
}

/// Conceptual source-conversation bucket grouping topic-scoped email threads,
/// with a customizable character persona.
struct SourceConversation
{
    string id;
    string harness;
    string title;
    string personaName;
    string personaArchetype;
    string personaIcon;
    string personaAccent;
    string personaTagline;
    string personaTonePrompt;
    int topicCount;
    int unreadCount;
    string createdAt;
    string updatedAt;
}

/// Single-topic thread inside a source conversation bucket (renders as a mail-piece card).
struct TopicThread
{
    string id;
    string sourceConversationId;
    string harness;
    string title;
    string cardImagePath;
    string fallbackIcon = "sparkles";
    string fallbackTint = "#3B82F6";
    string status = MessageStatus.open;
    string mergedIntoTopicId;
    string previewSummary;
    int messageCount;
    bool hasReport;
    string createdAt;
    string updatedAt;
}

/// Currently selected conversation/topic/message synced for the context-locked live viewer.
struct ActiveSelection
{
    string sourceConversationId;
    string topicId;
    string messageId;
    string updatedAt;
}

struct MailMessage
{
    string id;
    string conversationId;
    string sourceConversationId;
    string topicId;
    string harness;
    string senderRole = "agent"; // "agent" | "user"
    string channel = "gent-mail";
    string fromAddr;
    string toAddr;
    string subject;
    string greeting;
    string summary;
    string bodyText;
    string bodyMarkdown;
    string signature;
    string[] initiativeNotes;
    string deeplink;
    string reportId;
    string reportPath;
    string reportUrl;
    string typstPdfPath;
    string status = MessageStatus.open;
    bool needsFollowup;
    string invalidatedBy;
    string invalidatedReason;
    string externalMessageId;
    string gmailMessageId;
    string inReplyTo;
    string replyText;
    bool deliveredViaBus;
    ActivityLogItem[] activityLog;
    BoilerplateItem[] endingBoilerplate;
    FileChip[] fileChips;
    string[] referencedTopicIds;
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
    string sourceConversationId;
    string topicId;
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
    int topicCount;
    int conversationCount;
    int[string] byHarness;
}

/// Infer Antigravity-style file chip kind from a path.
string inferFileChipKind(string path) @safe pure
{
    import std.string : toLower;
    auto p = path.toLower;
    if (p.length >= 3 && p[$ - 3 .. $] == ".md") return "md";
    if (p.length >= 5 && p[$ - 5 .. $] == ".adoc") return "doc";
    if (p.length >= 5 && p[$ - 5 .. $] == ".json") return "json";
    if (p.length >= 6 && p[$ - 6 .. $] == ".json5") return "json";
    if (p.length >= 4 && (p[$ - 4 .. $] == ".kdl" || p[$ - 4 .. $] == ".sdl" || p[$ - 4 .. $] == ".yml" || p[$ - 4 .. $] == ".toml")) return "config";
    if (p.length >= 2 && (p[$ - 2 .. $] == ".d" || p[$ - 3 .. $] == ".ts" || p[$ - 3 .. $] == ".js" || p[$ - 3 .. $] == ".py" || p[$ - 3 .. $] == ".rs")) return "code";
    return "other";
}

JSONValue fileChipToJson(const ref FileChip c) @safe
{
    JSONValue j = JSONValue.emptyObject;
    j["path"] = c.path;
    j["label"] = c.label.length ? c.label : c.path;
    j["kind"] = c.kind.length ? c.kind : inferFileChipKind(c.path);
    j["added"] = c.added;
    j["removed"] = c.removed;
    if (c.lineStart > 0) j["lineStart"] = c.lineStart;
    if (c.lineEnd > 0) j["lineEnd"] = c.lineEnd;
    return j;
}

FileChip fileChipFromJson(const ref JSONValue j) @safe
{
    FileChip c;
    if (j.type != JSONType.object) return c;
    if (auto p = "path" in j) if (p.type == JSONType.string) c.path = p.str;
    if (auto p = "label" in j) if (p.type == JSONType.string) c.label = p.str;
    if (auto p = "kind" in j) if (p.type == JSONType.string) c.kind = p.str;
    if (!c.kind.length) c.kind = inferFileChipKind(c.path);
    if (!c.label.length)
    {
        import std.path : baseName;
        c.label = baseName(c.path);
    }
    if (auto p = "added" in j) if (p.type == JSONType.integer) c.added = cast(int) p.integer;
    if (auto p = "removed" in j) if (p.type == JSONType.integer) c.removed = cast(int) p.integer;
    if (auto p = "lineStart" in j) if (p.type == JSONType.integer) c.lineStart = cast(int) p.integer;
    if (auto p = "lineEnd" in j) if (p.type == JSONType.integer) c.lineEnd = cast(int) p.integer;
    return c;
}

JSONValue activityItemToJson(const ref ActivityLogItem a) @safe
{
    JSONValue j = JSONValue.emptyObject;
    j["label"] = a.label;
    j["kind"] = a.kind;
    j["status"] = a.status;
    j["durationMs"] = a.durationMs;
    j["detail"] = a.detail;
    JSONValue[] kids;
    foreach (ref ch; a.children)
        kids ~= activityItemToJson(ch);
    j["children"] = JSONValue(kids);
    JSONValue[] chips;
    foreach (ref fc; a.fileChips)
        chips ~= fileChipToJson(fc);
    j["fileChips"] = JSONValue(chips);
    return j;
}

ActivityLogItem activityItemFromJson(const ref JSONValue j) @trusted
{
    ActivityLogItem a;
    if (j.type != JSONType.object) return a;
    if (auto p = "label" in j) if (p.type == JSONType.string) a.label = p.str;
    if (auto p = "kind" in j) if (p.type == JSONType.string) a.kind = p.str;
    if (auto p = "status" in j) if (p.type == JSONType.string) a.status = p.str;
    if (auto p = "durationMs" in j) if (p.type == JSONType.integer) a.durationMs = p.integer;
    if (auto p = "detail" in j) if (p.type == JSONType.string) a.detail = p.str;
    if (auto p = "children" in j) if (p.type == JSONType.array)
        foreach (ref ch; p.array)
            a.children ~= activityItemFromJson(ch);
    if (auto p = "fileChips" in j) if (p.type == JSONType.array)
        foreach (ref fc; p.array)
            a.fileChips ~= fileChipFromJson(fc);
    return a;
}

JSONValue boilerplateItemToJson(const ref BoilerplateItem b) @safe
{
    JSONValue j = JSONValue.emptyObject;
    j["label"] = b.label;
    j["status"] = b.status;
    j["detail"] = b.detail;
    return j;
}

BoilerplateItem boilerplateItemFromJson(const ref JSONValue j) @safe
{
    BoilerplateItem b;
    if (j.type != JSONType.object) return b;
    if (auto p = "label" in j) if (p.type == JSONType.string) b.label = p.str;
    if (auto p = "status" in j) if (p.type == JSONType.string) b.status = p.str;
    if (auto p = "detail" in j) if (p.type == JSONType.string) b.detail = p.str;
    return b;
}

string serializeFileChips(const FileChip[] list) @safe
{
    JSONValue[] arr;
    foreach (ref c; list) arr ~= fileChipToJson(c);
    return JSONValue(arr).toString();
}

FileChip[] deserializeFileChips(string raw) @trusted
{
    FileChip[] outList;
    if (!raw.length) return outList;
    try
    {
        auto j = parseJSON(raw);
        if (j.type == JSONType.array)
            foreach (ref el; j.array)
                outList ~= fileChipFromJson(el);
    }
    catch (Exception) {}
    return outList;
}

string serializeActivityLog(const ActivityLogItem[] list) @safe
{
    JSONValue[] arr;
    foreach (ref a; list) arr ~= activityItemToJson(a);
    return JSONValue(arr).toString();
}

ActivityLogItem[] deserializeActivityLog(string raw) @trusted
{
    ActivityLogItem[] outList;
    if (!raw.length) return outList;
    try
    {
        auto j = parseJSON(raw);
        if (j.type == JSONType.array)
            foreach (ref el; j.array)
                outList ~= activityItemFromJson(el);
    }
    catch (Exception) {}
    return outList;
}

string serializeBoilerplate(const BoilerplateItem[] list) @safe
{
    JSONValue[] arr;
    foreach (ref b; list) arr ~= boilerplateItemToJson(b);
    return JSONValue(arr).toString();
}

BoilerplateItem[] deserializeBoilerplate(string raw) @trusted
{
    BoilerplateItem[] outList;
    if (!raw.length) return outList;
    try
    {
        auto j = parseJSON(raw);
        if (j.type == JSONType.array)
            foreach (ref el; j.array)
                outList ~= boilerplateItemFromJson(el);
    }
    catch (Exception) {}
    return outList;
}

string serializeStringList(const string[] list) @safe
{
    JSONValue[] arr;
    foreach (s; list) arr ~= JSONValue(s);
    return JSONValue(arr).toString();
}

string[] deserializeStringList(string raw) @trusted
{
    string[] outList;
    if (!raw.length) return outList;
    try
    {
        auto j = parseJSON(raw);
        if (j.type == JSONType.array)
            foreach (ref el; j.array)
                if (el.type == JSONType.string)
                    outList ~= el.str;
    }
    catch (Exception) {}
    return outList;
}

/// Populate a `MailMessage`'s structured 3-layer fields from a `response-layers.schema.json` JSON payload.
void applyLayersJson(ref MailMessage m, string rawJson) @trusted
{
    import std.array : join;
    if (!rawJson.length) return;
    auto j = parseJSON(rawJson);
    if (j.type != JSONType.object) return;
    if (auto p = "channel" in j) if (p.type == JSONType.string && p.str.length) m.channel = p.str;
    if (auto p = "harness" in j) if (p.type == JSONType.string && p.str.length) m.harness = normalizeHarnessId(p.str);
    if (auto p = "sourceConversationId" in j) if (p.type == JSONType.string && p.str.length)
        m.sourceConversationId = p.str;
    if (auto p = "topicId" in j) if (p.type == JSONType.string && p.str.length) m.topicId = p.str;
    if (auto p = "referencedTopicIds" in j) if (p.type == JSONType.array)
    {
        foreach (ref el; p.array)
            if (el.type == JSONType.string && el.str.length)
                m.referencedTopicIds ~= el.str;
    }
    if (auto p = "fileChips" in j) if (p.type == JSONType.array)
    {
        foreach (ref el; p.array)
            m.fileChips ~= fileChipFromJson(el);
    }
    if (auto rpt = "report" in j) if (rpt.type == JSONType.object)
    {
        if (auto p = "htmlUrl" in *rpt) if (p.type == JSONType.string && p.str.length) m.reportUrl = p.str;
        if (auto p = "typstPdfPath" in *rpt) if (p.type == JSONType.string && p.str.length) m.typstPdfPath = p.str;
    }
    if (auto layers = "layers" in j) if (layers.type == JSONType.object)
    {
        if (auto act = "activityLog" in *layers) if (act.type == JSONType.array)
            foreach (ref el; act.array)
                m.activityLog ~= activityItemFromJson(el);
        if (auto end = "endingBoilerplate" in *layers) if (end.type == JSONType.array)
            foreach (ref el; end.array)
                m.endingBoilerplate ~= boilerplateItemFromJson(el);
        if (auto b = "body" in *layers) if (b.type == JSONType.object)
        {
            if (auto p = "greeting" in *b) if (p.type == JSONType.string) m.greeting = p.str;
            if (auto p = "signature" in *b) if (p.type == JSONType.string) m.signature = p.str;
            if (auto p = "summary" in *b) if (p.type == JSONType.string && p.str.length) m.summary = p.str;
            if (auto p = "initiativeNotes" in *b) if (p.type == JSONType.array)
                foreach (ref el; p.array)
                    if (el.type == JSONType.string)
                        m.initiativeNotes ~= el.str;
            if (auto p = "markdown" in *b) if (p.type == JSONType.string && p.str.length)
                m.bodyMarkdown = p.str;
            if (auto p = "paragraphs" in *b) if (p.type == JSONType.array)
            {
                string[] paras;
                foreach (ref el; p.array)
                    if (el.type == JSONType.string && el.str.length)
                        paras ~= el.str;
                if (paras.length && !m.bodyMarkdown.length)
                    m.bodyMarkdown = paras.join("\n\n");
                if (paras.length && !m.bodyText.length)
                    m.bodyText = paras.join("\n\n");
            }
        }
    }
}

JSONValue sourceConversationToJson(const ref SourceConversation sc) @safe
{
    JSONValue j = JSONValue.emptyObject;
    j["id"] = sc.id;
    j["harness"] = sc.harness;
    j["title"] = sc.title;
    j["personaName"] = sc.personaName;
    j["personaArchetype"] = sc.personaArchetype;
    j["personaIcon"] = sc.personaIcon;
    j["personaAccent"] = sc.personaAccent;
    j["personaTagline"] = sc.personaTagline;
    j["personaTonePrompt"] = sc.personaTonePrompt;
    j["topicCount"] = sc.topicCount;
    j["unreadCount"] = sc.unreadCount;
    j["createdAt"] = sc.createdAt;
    j["updatedAt"] = sc.updatedAt;
    return j;
}

JSONValue topicToJson(const ref TopicThread t) @safe
{
    JSONValue j = JSONValue.emptyObject;
    j["id"] = t.id;
    j["sourceConversationId"] = t.sourceConversationId;
    j["harness"] = t.harness;
    j["title"] = t.title;
    j["cardImagePath"] = t.cardImagePath;
    j["fallbackIcon"] = t.fallbackIcon;
    j["fallbackTint"] = t.fallbackTint;
    j["status"] = t.status;
    j["mergedIntoTopicId"] = t.mergedIntoTopicId;
    j["previewSummary"] = t.previewSummary;
    j["messageCount"] = t.messageCount;
    j["hasReport"] = t.hasReport;
    j["createdAt"] = t.createdAt;
    j["updatedAt"] = t.updatedAt;
    return j;
}

JSONValue messageToJson(const ref MailMessage m) @safe
{
    JSONValue j = JSONValue.emptyObject;
    j["id"] = m.id;
    j["conversationId"] = m.conversationId;
    j["sourceConversationId"] = m.sourceConversationId;
    j["topicId"] = m.topicId;
    j["harness"] = m.harness;
    j["senderRole"] = m.senderRole;
    j["channel"] = m.channel;
    j["fromAddr"] = m.fromAddr;
    j["toAddr"] = m.toAddr;
    j["subject"] = m.subject;
    j["greeting"] = m.greeting;
    j["summary"] = m.summary;
    j["bodyText"] = m.bodyText;
    j["bodyMarkdown"] = m.bodyMarkdown;
    j["signature"] = m.signature;
    JSONValue[] initArr;
    foreach (n; m.initiativeNotes) initArr ~= JSONValue(n);
    j["initiativeNotes"] = JSONValue(initArr);
    j["deeplink"] = m.deeplink;
    j["reportId"] = m.reportId;
    j["reportPath"] = m.reportPath;
    j["reportUrl"] = m.reportUrl;
    j["typstPdfPath"] = m.typstPdfPath;
    j["status"] = m.status;
    j["needsFollowup"] = m.needsFollowup;
    j["invalidatedBy"] = m.invalidatedBy;
    j["invalidatedReason"] = m.invalidatedReason;
    j["externalMessageId"] = m.externalMessageId;
    j["gmailMessageId"] = m.gmailMessageId;
    j["inReplyTo"] = m.inReplyTo;
    j["replyText"] = m.replyText;
    j["deliveredViaBus"] = m.deliveredViaBus;
    JSONValue[] actArr;
    foreach (ref a; m.activityLog) actArr ~= activityItemToJson(a);
    j["activityLog"] = JSONValue(actArr);
    JSONValue[] endArr;
    foreach (ref b; m.endingBoilerplate) endArr ~= boilerplateItemToJson(b);
    j["endingBoilerplate"] = JSONValue(endArr);
    JSONValue[] fcArr;
    foreach (ref fc; m.fileChips) fcArr ~= fileChipToJson(fc);
    j["fileChips"] = JSONValue(fcArr);
    JSONValue[] refArr;
    foreach (r; m.referencedTopicIds) refArr ~= JSONValue(r);
    j["referencedTopicIds"] = JSONValue(refArr);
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
    j["topicCount"] = c.topicCount;
    j["conversationCount"] = c.conversationCount;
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
    case "grok-bot":
        return "Grok Bot";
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
        HarnessAddress("grok-bot", "Grok Bot", "grok-bot", "grok-bot@" ~ d, true),
        HarnessAddress("harness", "DevCentr Harness", "harness", "harness@" ~ d, true),
        HarnessAddress("hermes", "Hermes", "hermes", "hermes@" ~ d, true),
    ];
}
