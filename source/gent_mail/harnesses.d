/// Declarative harness profiles: compiled-in defaults merged with runtime user `*.kdl` profiles.
/// Also builds GitHub Issue and PR submission URLs for contributing custom harness profiles back.
module gent_mail.harnesses;

import gent_mail.config : gentMailConfigDir;
import gent_mail.model : HarnessAddress, normalizeHarnessId;
import kdl;
import std.algorithm : canFind, sort;
import std.array : join;
import std.file : dirEntries, exists, mkdirRecurse, readText, SpanMode, write;
import std.path : buildPath;
import std.string : endsWith, replace, strip, toLower;
import std.uri : encodeComponent;

/// Declarative metadata for an agent harness integrated with Gent Mail.
struct HarnessProfile
{
    string id;
    string displayName;
    string localPart;
    string icon = "terminal";
    string accentColor = "#E0249A";
    string[] features;
    bool builtIn;
    string sourcePath; /// Empty for compiled-in profiles; disk path for custom user profiles.

    bool hasFeature(string f) const @safe pure nothrow
    {
        foreach (x; features)
            if (x == f)
                return true;
        return false;
    }

    HarnessAddress toAddress(string domain) const @safe pure
    {
        const d = domain.length ? domain : "gent.local";
        const lp = localPart.length ? localPart : id;
        return HarnessAddress(id, displayName.length ? displayName : id, lp, lp ~ "@" ~ d, true);
    }
}

string userHarnessesDir() @trusted
{
    return buildPath(gentMailConfigDir(), "harnesses");
}

private string childArgString(const KdlNode* parent, string childName, string fallback = "") @trusted
{
    foreach (ref ch; parent.children)
    {
        if (ch.name == childName && ch.arguments.length && ch.arguments[0].kind == KdlValueKind.string_)
            return ch.arguments[0].asString;
    }
    return fallback;
}

/// Parse one or more `harness "<id>" { ... }` nodes from a KDL document string.
HarnessProfile[] parseHarnessProfilesKdl(string rawKdl, bool builtIn, string sourcePath = "") @trusted
{
    HarnessProfile[] outList;
    if (!rawKdl.strip.length)
        return outList;
    try
    {
        auto doc = parseKdl(rawKdl);
        foreach (ref node; doc.nodes)
        {
            if (node.name != "harness" || !node.arguments.length
                || node.arguments[0].kind != KdlValueKind.string_)
                continue;
            const id = normalizeHarnessId(node.arguments[0].asString);
            if (!id.length)
                continue;
            HarnessProfile p;
            p.id = id;
            p.displayName = childArgString(&node, "display-name", id);
            p.localPart = childArgString(&node, "local-part", id);
            p.icon = childArgString(&node, "icon", "terminal");
            p.accentColor = childArgString(&node, "accent-color", "#E0249A");
            p.builtIn = builtIn;
            p.sourcePath = sourcePath;
            foreach (ref ch; node.children)
            {
                if (ch.name == "feature" && ch.arguments.length
                    && ch.arguments[0].kind == KdlValueKind.string_)
                {
                    const feat = ch.arguments[0].asString.strip;
                    if (feat.length && !p.features.canFind(feat))
                        p.features ~= feat;
                }
            }
            outList ~= p;
        }
    }
    catch (Exception)
    {
    }
    return outList;
}

/// Load compiled-in profiles merged with any dynamic user profiles found in `customDir`.
HarnessProfile[] loadAllHarnessProfiles(string customDir = "") @trusted
{
    HarnessProfile[] compiled = parseHarnessProfilesKdl(import("harnesses/profiles.kdl"), true);
    HarnessProfile[string] byId;
    string[] order;
    foreach (p; compiled)
    {
        byId[p.id] = p;
        order ~= p.id;
    }

    const dir = customDir.length ? customDir : userHarnessesDir();
    if (exists(dir))
    {
        try
        {
            string[] files;
            foreach (entry; dirEntries(dir, SpanMode.shallow))
            {
                if (entry.isFile && entry.name.toLower.endsWith(".kdl"))
                    files ~= entry.name;
            }
            files.sort();
            foreach (fp; files)
            {
                auto parsed = parseHarnessProfilesKdl(readText(fp), false, fp);
                foreach (p; parsed)
                {
                    if (p.id !in byId)
                        order ~= p.id;
                    byId[p.id] = p;
                }
            }
        }
        catch (Exception)
        {
        }
    }

    HarnessProfile[] result;
    result.reserve(order.length);
    foreach (id; order)
        result ~= byId[id];
    return result;
}

/// Look up a single harness profile by id (or return a sensible default).
HarnessProfile findHarnessProfile(const(HarnessProfile)[] profiles, string harnessId) @safe pure
{
    const norm = normalizeHarnessId(harnessId);
    foreach (ref p; profiles)
        if (p.id == norm)
            return HarnessProfile(p.id, p.displayName, p.localPart, p.icon, p.accentColor,
                p.features.dup, p.builtIn, p.sourcePath);
    HarnessProfile fallback;
    fallback.id = norm.length ? norm : "agent";
    fallback.displayName = norm.length ? norm : "Agent";
    fallback.localPart = fallback.id;
    fallback.icon = "terminal";
    return fallback;
}

/// Format a `HarnessProfile` as canonical KDL text for saving or contributing upstream.
string formatHarnessProfileKdl(const ref HarnessProfile p) @safe pure
{
    string esc(string s) @safe pure
    {
        return s.replace("\\", "\\\\").replace("\"", "\\\"");
    }
    string[] lines = [
        `harness "` ~ esc(p.id) ~ `" {`,
        `    display-name "` ~ esc(p.displayName) ~ `"`,
        `    local-part "` ~ esc(p.localPart.length ? p.localPart : p.id) ~ `"`,
        `    icon "` ~ esc(p.icon.length ? p.icon : "terminal") ~ `"`,
        `    accent-color "` ~ esc(p.accentColor.length ? p.accentColor : "#E0249A") ~ `"`,
    ];
    foreach (f; p.features)
        lines ~= `    feature "` ~ esc(f) ~ `"`;
    lines ~= `}`;
    return lines.join("\n") ~ "\n";
}

/// Save a custom harness profile under `userHarnessesDir()/<id>.kdl`.
string saveCustomHarnessProfile(const ref HarnessProfile p, string customDir = "") @trusted
{
    const id = normalizeHarnessId(p.id);
    if (!id.length)
        throw new Exception("Harness ID cannot be empty.");
    HarnessProfile clean = HarnessProfile(id, p.displayName, p.localPart, p.icon,
        p.accentColor, p.features.dup, false, p.sourcePath);
    if (!clean.displayName.length) clean.displayName = id;
    if (!clean.localPart.length) clean.localPart = id;
    if (!clean.icon.length) clean.icon = "terminal";
    if (!clean.accentColor.length) clean.accentColor = "#E0249A";

    const dir = customDir.length ? customDir : userHarnessesDir();
    if (!exists(dir))
        mkdirRecurse(dir);
    const outPath = buildPath(dir, id ~ ".kdl");
    write(outPath, formatHarnessProfileKdl(clean));
    return outPath;
}

/// Build a pre-filled GitHub Issue URL proposing a new compiled-in harness profile.
string buildHarnessIssueUrl(const ref HarnessProfile p) @trusted
{
    const title = "Add harness profile: " ~ p.displayName ~ " (" ~ p.id ~ ")";
    const bodyText = "I added a custom harness profile locally and would like to submit it as a built-in profile:\n\n```kdl\n"
        ~ formatHarnessProfileKdl(p) ~ "```\n";
    return "https://github.com/dev-centr/gent-mail/issues/new?title="
        ~ encodeComponent(title) ~ "&body=" ~ encodeComponent(bodyText);
}

/// Build a GitHub web-editor URL to contribute the profile directly as a PR against `assets/harnesses/profiles.kdl`.
string buildHarnessPrUrl(const ref HarnessProfile p) @trusted
{
    return "https://github.com/dev-centr/gent-mail/edit/main/assets/harnesses/profiles.kdl";
}

/// Infer a project-related Lucide icon key for a Source Conversation bucket
/// (falls back to the conversation's persona icon when no project keyword matches).
string inferProjectIconKey(string title, string personaIcon) @safe pure nothrow
{
    char[] lower;
    lower.length = title.length;
    foreach (i, char c; title)
        lower[i] = (c >= 'A' && c <= 'Z') ? cast(char)(c + 32) : c;
    const s = lower.idup;
    if (s.canFind("mail") || s.canFind("gent")) return "layers";
    if (s.canFind("docs") || s.canFind("guide") || s.canFind("book")) return "book-open";
    if (s.canFind("web") || s.canFind("dns") || s.canFind("cloudflare") || s.canFind("site")) return "globe";
    if (s.canFind("ui") || s.canFind("theme") || s.canFind("design") || s.canFind("palette")) return "palette";
    if (s.canFind("bug") || s.canFind("fix") || s.canFind("issue")) return "bug";
    if (s.canFind("cli") || s.canFind("shell") || s.canFind("terminal")) return "terminal";
    if (s.canFind("note") || s.canFind("notorious")) return "sticky-note";
    if (s.canFind("build") || s.canFind("tool") || s.canFind("installer")) return "wrench";
    if (s.canFind("security") || s.canFind("auth") || s.canFind("vault")) return "shield";
    if (s.canFind("perf") || s.canFind("bench") || s.canFind("gauge")) return "gauge";
    if (s.canFind("code") || s.canFind("repo") || s.canFind("api")) return "code";
    return personaIcon.length ? personaIcon : "folder";
}

unittest
{
    auto builtins = loadAllHarnessProfiles("Z:\\nonexistent-gent-mail-test-dir");
    assert(builtins.length >= 10);
    auto agy = findHarnessProfile(builtins, "antigravity");
    assert(agy.id == "agy");
    assert(agy.displayName == "Antigravity");
    assert(agy.icon == "sparkles");
    assert(agy.hasFeature("deeplinks"));

    HarnessProfile custom;
    custom.id = "my-agent";
    custom.displayName = "My Agent";
    custom.localPart = "my-agent";
    custom.icon = "code";
    custom.accentColor = "#22C55E";
    custom.features = ["replies", "activity-log"];
    const kdlText = formatHarnessProfileKdl(custom);
    auto reparsed = parseHarnessProfilesKdl(kdlText, false);
    assert(reparsed.length == 1);
    assert(reparsed[0].id == "my-agent");
    assert(reparsed[0].displayName == "My Agent");
    assert(reparsed[0].hasFeature("replies"));
    assert(buildHarnessIssueUrl(custom).canFind("github.com/dev-centr/gent-mail/issues/new"));
    assert(inferProjectIconKey("Gent Mail UI", "sparkles") == "layers");
}
