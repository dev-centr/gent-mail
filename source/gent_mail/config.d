module gent_mail.config;

import kdl;
import std.conv : to;
import std.file : exists, mkdirRecurse, readText, write;
import std.path : buildPath, dirName;
import std.process : environment;
import std.string : strip, toLower;

import gent_mail.model;

struct GentMailConfig
{
    string domain = "gent.local";
    string destinationEmail;
    string emailProvider = "local-only"; // local-only | gmail-cli | cloudflare-email
    bool emailMirror = true;
    bool autoDeleteEmailOnInvalidate = true;
    string dnsProvider = "cloudflare"; // cloudflare | generic
    string cloudflareZoneId;
    string cloudflareAccountId;
    string listenHost = "127.0.0.1";
    ushort listenPort = 47821;
    string agentBusExe = "agent-bus";
    string agentBusProfilesDir;
    string lastSeenChangelogVersion;
    bool showWhatsNewAfterUpdate = true;
    bool hasThemeOverride;
    bool isDark = true;
    float leftPaneWidth = 220f;
    float centerPaneWidth = 360f;
    HarnessAddress[] harnesses;
}

string gentMailConfigDir() @trusted
{
    version (Windows)
    {
        auto base = environment.get("LOCALAPPDATA", "");
        if (!base.length)
            base = environment.get("APPDATA", ".");
        return buildPath(base, "DevCentr", "GentMail");
    }
    else
    {
        auto xdg = environment.get("XDG_CONFIG_HOME", "");
        if (xdg.length)
            return buildPath(xdg, "devcentr", "gent-mail");
        return buildPath(environment.get("HOME", "."), ".config", "devcentr", "gent-mail");
    }
}

string gentMailDataDir() @trusted
{
    version (Windows)
    {
        auto base = environment.get("LOCALAPPDATA", "");
        if (!base.length)
            base = environment.get("APPDATA", ".");
        return buildPath(base, "DevCentr", "GentMail", "data");
    }
    else
    {
        auto xdg = environment.get("XDG_DATA_HOME", "");
        if (xdg.length)
            return buildPath(xdg, "devcentr", "gent-mail");
        return buildPath(environment.get("HOME", "."), ".local", "share", "devcentr", "gent-mail");
    }
}

string gentMailConfigPath() @trusted
{
    return buildPath(gentMailConfigDir(), "config.kdl");
}

private string nodeStr(const KdlDocument* doc, string key, string fallback) @trusted
{
    auto n = doc.node(key);
    if (n !is null && n.arguments.length && n.arguments[0].kind == KdlValueKind.string_)
        return n.arguments[0].asString;
    return fallback;
}

private bool nodeBool(const KdlDocument* doc, string key, bool fallback) @trusted
{
    auto n = doc.node(key);
    if (n !is null && n.arguments.length && n.arguments[0].kind == KdlValueKind.bool_)
        return n.arguments[0].asBool;
    return fallback;
}

private long nodeInt(const KdlDocument* doc, string key, long fallback) @trusted
{
    auto n = doc.node(key);
    if (n !is null && n.arguments.length && (n.arguments[0].kind == KdlValueKind.int_ || n.arguments[0].kind == KdlValueKind.float_))
        return n.arguments[0].asInt;
    return fallback;
}

private double nodeFloat(const KdlDocument* doc, string key, double fallback) @trusted
{
    auto n = doc.node(key);
    if (n !is null && n.arguments.length && (n.arguments[0].kind == KdlValueKind.float_ || n.arguments[0].kind == KdlValueKind.int_))
        return n.arguments[0].asFloat;
    return fallback;
}

GentMailConfig loadConfig(string path = "") @trusted
{
    GentMailConfig cfg;
    auto target = path.length ? path : gentMailConfigPath();
    if (!exists(target))
    {
        cfg.harnesses = defaultHarnesses(cfg.domain);
        return cfg;
    }
    try
    {
        auto doc = parseKdl(readText(target));
        cfg.domain = nodeStr(&doc, "domain", cfg.domain);
        cfg.destinationEmail = nodeStr(&doc, "destination-email", cfg.destinationEmail);
        cfg.emailProvider = nodeStr(&doc, "email-provider", cfg.emailProvider);
        cfg.emailMirror = nodeBool(&doc, "email-mirror", cfg.emailMirror);
        cfg.autoDeleteEmailOnInvalidate = nodeBool(&doc, "auto-delete-email-on-invalidate", cfg.autoDeleteEmailOnInvalidate);
        cfg.dnsProvider = nodeStr(&doc, "dns-provider", cfg.dnsProvider);
        cfg.cloudflareZoneId = nodeStr(&doc, "cloudflare-zone-id", cfg.cloudflareZoneId);
        cfg.cloudflareAccountId = nodeStr(&doc, "cloudflare-account-id", cfg.cloudflareAccountId);
        cfg.listenHost = nodeStr(&doc, "listen-host", cfg.listenHost);
        auto portVal = nodeInt(&doc, "listen-port", cfg.listenPort);
        if (portVal > 0 && portVal <= 65535)
            cfg.listenPort = cast(ushort) portVal;
        cfg.agentBusExe = nodeStr(&doc, "agent-bus-exe", cfg.agentBusExe);
        cfg.agentBusProfilesDir = nodeStr(&doc, "agent-bus-profiles", cfg.agentBusProfilesDir);
        cfg.lastSeenChangelogVersion = nodeStr(&doc, "last-seen-changelog-version", cfg.lastSeenChangelogVersion);
        cfg.showWhatsNewAfterUpdate = nodeBool(&doc, "show-whats-new-after-update", cfg.showWhatsNewAfterUpdate);
        cfg.hasThemeOverride = nodeBool(&doc, "has-theme-override", cfg.hasThemeOverride);
        cfg.isDark = nodeBool(&doc, "is-dark", cfg.isDark);
        cfg.leftPaneWidth = cast(float) nodeFloat(&doc, "left-pane-width", cfg.leftPaneWidth);
        cfg.centerPaneWidth = cast(float) nodeFloat(&doc, "center-pane-width", cfg.centerPaneWidth);

        if (auto hn = doc.node("harnesses"))
        {
            foreach (c; hn.childrenNamed("harness"))
            {
                if (!c.arguments.length || c.arguments[0].kind != KdlValueKind.string_)
                    continue;
                HarnessAddress h;
                h.id = c.arguments[0].asString;
                if (auto p = c.property("name"))
                    h.displayName = p.value.asString;
                else
                    h.displayName = harnessDisplayName(h.id);
                if (auto p = c.property("local"))
                    h.localPart = p.value.asString;
                else
                    h.localPart = h.id == "agy" ? "antigravity" : h.id;
                if (auto p = c.property("address"))
                    h.address = p.value.asString;
                else
                    h.address = h.localPart ~ "@" ~ cfg.domain;
                if (auto p = c.property("enabled"))
                    h.enabled = p.value.asBool;
                cfg.harnesses ~= h;
            }
        }
    }
    catch (Exception)
    {
    }
    if (!cfg.harnesses.length)
        cfg.harnesses = defaultHarnesses(cfg.domain);
    return cfg;
}

private string kdlEsc(string s) @safe pure
{
    import std.array : replace;
    return s.replace(`\`, `\\`).replace(`"`, `\"`).replace("\n", `\n`).replace("\r", "");
}

void saveConfig(const ref GentMailConfig cfg, string path = "") @trusted
{
    auto target = path.length ? path : gentMailConfigPath();
    auto parent = dirName(target);
    if (!exists(parent))
        mkdirRecurse(parent);

    string txt = "// Gent Mail configuration (no secrets; Cloudflare token comes from CLOUDFLARE_API_TOKEN env var)\n";
    txt ~= "domain \"" ~ kdlEsc(cfg.domain) ~ "\"\n";
    txt ~= "destination-email \"" ~ kdlEsc(cfg.destinationEmail) ~ "\"\n";
    txt ~= "email-provider \"" ~ kdlEsc(cfg.emailProvider) ~ "\"\n";
    txt ~= "email-mirror " ~ (cfg.emailMirror ? "#true" : "#false") ~ "\n";
    txt ~= "auto-delete-email-on-invalidate " ~ (cfg.autoDeleteEmailOnInvalidate ? "#true" : "#false") ~ "\n";
    txt ~= "dns-provider \"" ~ kdlEsc(cfg.dnsProvider) ~ "\"\n";
    txt ~= "cloudflare-zone-id \"" ~ kdlEsc(cfg.cloudflareZoneId) ~ "\"\n";
    txt ~= "cloudflare-account-id \"" ~ kdlEsc(cfg.cloudflareAccountId) ~ "\"\n";
    txt ~= "listen-host \"" ~ kdlEsc(cfg.listenHost) ~ "\"\n";
    txt ~= "listen-port " ~ cfg.listenPort.to!string ~ "\n";
    txt ~= "agent-bus-exe \"" ~ kdlEsc(cfg.agentBusExe) ~ "\"\n";
    txt ~= "agent-bus-profiles \"" ~ kdlEsc(cfg.agentBusProfilesDir) ~ "\"\n";
    txt ~= "last-seen-changelog-version \"" ~ kdlEsc(cfg.lastSeenChangelogVersion) ~ "\"\n";
    txt ~= "show-whats-new-after-update " ~ (cfg.showWhatsNewAfterUpdate ? "#true" : "#false") ~ "\n";
    txt ~= "has-theme-override " ~ (cfg.hasThemeOverride ? "#true" : "#false") ~ "\n";
    txt ~= "is-dark " ~ (cfg.isDark ? "#true" : "#false") ~ "\n";
    txt ~= "left-pane-width " ~ (cast(int) cfg.leftPaneWidth).to!string ~ "\n";
    txt ~= "center-pane-width " ~ (cast(int) cfg.centerPaneWidth).to!string ~ "\n";
    txt ~= "\nharnesses {\n";
    auto list = cfg.harnesses.length ? cfg.harnesses : defaultHarnesses(cfg.domain);
    foreach (ref h; list)
    {
        txt ~= "    harness \"" ~ kdlEsc(h.id) ~ "\" name=\"" ~ kdlEsc(h.displayName)
            ~ "\" local=\"" ~ kdlEsc(h.localPart)
            ~ "\" address=\"" ~ kdlEsc(h.address)
            ~ "\" enabled=" ~ (h.enabled ? "#true" : "#false") ~ "\n";
    }
    txt ~= "}\n";
    write(target, txt);
}

/// Resolve the sender address for a harness id.
string addressForHarness(const ref GentMailConfig cfg, string harnessId) @safe pure
{
    auto norm = normalizeHarnessId(harnessId);
    foreach (ref h; cfg.harnesses)
    {
        if (h.id == norm || h.localPart == harnessId.strip.toLower)
            return h.address;
    }
    auto local = norm == "agy" ? "antigravity" : (norm.length ? norm : "gent-mail");
    return local ~ "@" ~ (cfg.domain.length ? cfg.domain : "gent.local");
}

/// Load structured What's new releases embedded from assets/changelog.kdl.
WhatsNewRelease[] loadWhatsNewReleases(string rawKdl = import("changelog.kdl")) @trusted
{
    WhatsNewRelease[] releases;
    try
    {
        auto doc = parseKdl(rawKdl);
        foreach (relNode; doc.nodesNamed("release"))
        {
            WhatsNewRelease rel;
            if (relNode.arguments.length && relNode.arguments[0].kind == KdlValueKind.string_)
                rel.versionText = relNode.arguments[0].asString;
            if (auto s = relNode.child("summary"))
                if (s.arguments.length) rel.summary = s.arguments[0].asString;
            if (auto h = relNode.child("full-notes-host"))
                if (h.arguments.length) rel.fullNotesHost = h.arguments[0].asString;
            if (auto u = relNode.child("full-notes-url"))
                if (u.arguments.length) rel.fullNotesUrl = u.arguments[0].asString;
            foreach (itNode; relNode.childrenNamed("item"))
            {
                WhatsNewItem it;
                if (auto n = itNode.child("icon"))
                    if (n.arguments.length) it.icon = n.arguments[0].asString;
                if (auto n = itNode.child("title"))
                    if (n.arguments.length) it.title = n.arguments[0].asString;
                if (auto n = itNode.child("body"))
                    if (n.arguments.length) it.body = n.arguments[0].asString;
                if (auto n = itNode.child("setting-target"))
                    if (n.arguments.length) it.settingTarget = n.arguments[0].asString;
                if (auto n = itNode.child("action-label"))
                    if (n.arguments.length) it.actionLabel = n.arguments[0].asString;
                rel.items ~= it;
            }
            releases ~= rel;
        }
    }
    catch (Exception)
    {
    }
    return releases;
}

unittest
{
    import std.file : remove, tempDir;
    import std.path : buildPath;

    auto tmp = buildPath(tempDir(), "gent-mail-cfg-test.kdl");
    scope (exit) { if (exists(tmp)) remove(tmp); }
    GentMailConfig c;
    c.domain = "example.org";
    c.destinationEmail = "user@example.com";
    c.listenPort = 48123;
    c.harnesses = defaultHarnesses("example.org");
    saveConfig(c, tmp);
    auto loaded = loadConfig(tmp);
    assert(loaded.domain == "example.org");
    assert(loaded.destinationEmail == "user@example.com");
    assert(loaded.listenPort == 48123);
    assert(loaded.harnesses.length == 8);
    assert(addressForHarness(loaded, "agy") == "antigravity@example.org");

    auto rels = loadWhatsNewReleases();
    assert(rels.length >= 1);
    assert(rels[0].versionText == "0.1.0");
    assert(rels[0].items.length == 4);
}
