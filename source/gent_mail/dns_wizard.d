module gent_mail.dns_wizard;

import std.algorithm : canFind, startsWith;
import std.array : appender;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.process : Config, environment, execute;
import std.string : strip, toLower;

import gent_mail.model;

struct DnsCheckResult
{
    bool ok;
    string provider;
    string zoneId;
    bool routingEnabled;
    bool catchAllEnabled;
    string[] configuredAddresses;
    string[] missingAddresses;
    string message;
}

struct DnsApplyResult
{
    bool ok;
    bool dryRun;
    string[] createdAddresses;
    string[] skippedAddresses;
    string message;
}

/// Build an explicit, non-catch-all DNS and Email Routing plan for any domain.
DnsPlan buildDnsPlan(string domain, string destinationEmail, string provider,
    const HarnessAddress[] harnesses) @safe
{
    DnsPlan plan;
    plan.domain = domain.length ? domain.strip : "example.com";
    plan.destinationEmail = destinationEmail.length ? destinationEmail.strip : "you@example.com";
    plan.provider = provider.length ? provider.strip.toLower : "cloudflare";
    plan.catchAllEnabled = false;

    if (plan.provider == "devcentr-managed")
    {
        auto tenant = plan.domain.length && plan.domain != "gent.local" && plan.domain != "example.com"
            ? plan.domain : "your-slug.users.devcentr.org";
        plan.domain = tenant;
        plan.notes ~= "DevCentr Managed Subdomain: zero DNS or Cloudflare setup required.";
        plan.notes ~= "Provision your subdomain at https://devcentr.org/gent-mail#pricing (MX, SPF, DKIM, and DMARC are managed for you).";
        plan.notes ~= "Inbound replies route directly to your destination address or agent-bus bridge without enabling a catch-all.";
    }
    else if (plan.provider == "cloudflare")
    {
        plan.records ~= DnsRecordSpec("MX", plan.domain, "route1.mx.cloudflare.net", 18,
            "Inbound mail routing (Cloudflare Email Routing)", true);
        plan.records ~= DnsRecordSpec("MX", plan.domain, "route2.mx.cloudflare.net", 92,
            "Inbound mail routing (Cloudflare Email Routing)", true);
        plan.records ~= DnsRecordSpec("MX", plan.domain, "route3.mx.cloudflare.net", 75,
            "Inbound mail routing (Cloudflare Email Routing)", true);
        plan.records ~= DnsRecordSpec("TXT", plan.domain,
            "v=spf1 include:_spf.mx.cloudflare.net ~all", -1,
            "Merge include:_spf.mx.cloudflare.net into any existing SPF record", true);
        plan.records ~= DnsRecordSpec("TXT", "_dmarc." ~ plan.domain,
            "v=DMARC1; p=none; rua=mailto:postmaster@" ~ plan.domain, -1,
            "Add only if no _dmarc record already exists (keep existing stricter policies)", false);
        plan.notes ~= "Enable Cloudflare Email Routing and verify " ~ plan.destinationEmail ~ " as a destination address.";
        plan.notes ~= "Do NOT enable a catch-all rule. Create only explicit literal forwarding rules listed below.";
        plan.notes ~= "Set CLOUDFLARE_API_TOKEN in your environment (never in config.kdl) to inspect or apply rules automatically.";
    }
    else
    {
        plan.records ~= DnsRecordSpec("MX", plan.domain, "mail." ~ plan.domain, 10,
            "Point MX to your mail provider or forwarding service", true);
        plan.records ~= DnsRecordSpec("TXT", plan.domain,
            "v=spf1 mx ~all", -1,
            "Authorize your outbound mail host (merge with existing SPF)", true);
        plan.records ~= DnsRecordSpec("TXT", "_dmarc." ~ plan.domain,
            "v=DMARC1; p=none; rua=mailto:postmaster@" ~ plan.domain, -1,
            "Add only if no _dmarc record already exists", false);
        plan.notes ~= "Configure explicit forwarding aliases below at your DNS or mail provider; avoid catch-all rules.";
    }

    auto list = harnesses.length ? harnesses : defaultHarnesses(plan.domain);
    foreach (ref h; list)
    {
        if (!h.enabled)
            continue;
        auto addr = h.address.length ? h.address : (h.localPart ~ "@" ~ plan.domain);
        plan.routingRules ~= DnsRoutingRuleSpec(
            "gent-mail-" ~ h.id,
            h.id,
            addr,
            plan.destinationEmail,
            true,
        );
    }
    return plan;
}

private string runCurl(string[] argv, out int status) @trusted
{
    auto res = execute(argv, null, Config.suppressConsole);
    status = res.status;
    return res.output;
}

/// Inspect live Cloudflare Email Routing rules using CLOUDFLARE_API_TOKEN from env.
DnsCheckResult checkCloudflareDns(string domain, string zoneId, const HarnessAddress[] harnesses) @trusted
{
    DnsCheckResult res;
    res.provider = "cloudflare";
    res.zoneId = zoneId;

    auto token = environment.get("CLOUDFLARE_API_TOKEN", "");
    if (!token.length)
    {
        res.message = "CLOUDFLARE_API_TOKEN is not set in the environment. Set it to query Cloudflare live, or use `gent-mail dns plan` offline.";
        return res;
    }
    if (!zoneId.length)
    {
        res.message = "cloudflare-zone-id is empty in config.kdl.";
        return res;
    }

    int st = 0;
    auto rulesOut = runCurl([
        "curl.exe", "-fsS",
        "-H", "Authorization: Bearer " ~ token,
        "-H", "Content-Type: application/json",
        "https://api.cloudflare.com/client/v4/zones/" ~ zoneId ~ "/email/routing/rules?per_page=50"
    ], st);
    if (st != 0)
    {
        res.message = "Cloudflare API request failed: " ~ rulesOut.strip;
        return res;
    }

    try
    {
        auto j = parseJSON(rulesOut);
        if ("result" in j && j["result"].type == JSONType.array)
        {
            foreach (r; j["result"].array)
            {
                bool enabled = ("enabled" in r && r["enabled"].type == JSONType.true_);
                if ("matchers" in r && r["matchers"].type == JSONType.array)
                {
                    foreach (m; r["matchers"].array)
                    {
                        if ("type" in m && m["type"].str == "all" && enabled)
                            res.catchAllEnabled = true;
                        else if ("type" in m && m["type"].str == "literal"
                            && "field" in m && m["field"].str == "to"
                            && "value" in m && m["value"].type == JSONType.string && enabled)
                            res.configuredAddresses ~= m["value"].str.toLower;
                    }
                }
            }
        }
        auto expected = harnesses.length ? harnesses : defaultHarnesses(domain);
        foreach (ref h; expected)
        {
            if (!h.enabled)
                continue;
            auto addr = (h.address.length ? h.address : (h.localPart ~ "@" ~ domain)).toLower;
            if (!res.configuredAddresses.canFind(addr))
                res.missingAddresses ~= addr;
        }
        res.routingEnabled = true;
        res.ok = true;
        res.message = format("Found %d active routing rule(s); %d harness address(es) missing; catch-all=%s.",
            res.configuredAddresses.length, res.missingAddresses.length, res.catchAllEnabled ? "ON (disable!)" : "off");
    }
    catch (Exception exc)
    {
        res.message = "Could not parse Cloudflare response: " ~ exc.msg;
    }
    return res;
}

/// Create missing explicit literal forwarding rules on Cloudflare (never enables catch-all).
DnsApplyResult applyCloudflareRouting(string domain, string destinationEmail, string zoneId,
    const HarnessAddress[] harnesses, bool dryRun) @trusted
{
    DnsApplyResult outRes;
    outRes.dryRun = dryRun;

    auto plan = buildDnsPlan(domain, destinationEmail, "cloudflare", harnesses);
    if (dryRun)
    {
        foreach (ref rr; plan.routingRules)
            outRes.createdAddresses ~= rr.fromAddress ~ " -> " ~ rr.forwardTo;
        outRes.ok = true;
        outRes.message = format("Dry run: would ensure %d explicit Cloudflare forwarding rule(s) (catch-all stays disabled).",
            outRes.createdAddresses.length);
        return outRes;
    }

    auto token = environment.get("CLOUDFLARE_API_TOKEN", "");
    if (!token.length || !zoneId.length)
    {
        outRes.message = "Set CLOUDFLARE_API_TOKEN and cloudflare-zone-id before applying live Cloudflare rules.";
        return outRes;
    }

    auto current = checkCloudflareDns(domain, zoneId, harnesses);
    if (!current.ok)
    {
        outRes.message = current.message;
        return outRes;
    }

    foreach (ref rr; plan.routingRules)
    {
        if (current.configuredAddresses.canFind(rr.fromAddress.toLower))
        {
            outRes.skippedAddresses ~= rr.fromAddress;
            continue;
        }
        JSONValue body = JSONValue.emptyObject;
        body["name"] = rr.name;
        body["enabled"] = true;
        body["priority"] = 0;
        JSONValue matcher = JSONValue.emptyObject;
        matcher["type"] = "literal";
        matcher["field"] = "to";
        matcher["value"] = rr.fromAddress;
        body["matchers"] = JSONValue([matcher]);
        JSONValue action = JSONValue.emptyObject;
        action["type"] = "forward";
        action["value"] = JSONValue([JSONValue(rr.forwardTo)]);
        body["actions"] = JSONValue([action]);

        int st = 0;
        auto resp = runCurl([
            "curl.exe", "-fsS", "-X", "POST",
            "-H", "Authorization: Bearer " ~ token,
            "-H", "Content-Type: application/json",
            "-d", body.toString(),
            "https://api.cloudflare.com/client/v4/zones/" ~ zoneId ~ "/email/routing/rules"
        ], st);
        if (st == 0)
            outRes.createdAddresses ~= rr.fromAddress;
        else
            outRes.message ~= "Failed " ~ rr.fromAddress ~ ": " ~ resp.strip ~ "\n";
    }
    outRes.ok = outRes.message.length == 0;
    if (outRes.ok)
        outRes.message = format("Created %d rule(s), skipped %d existing.",
            outRes.createdAddresses.length, outRes.skippedAddresses.length);
    return outRes;
}

unittest
{
    auto plan = buildDnsPlan("example.org", "me@example.com", "cloudflare", defaultHarnesses("example.org"));
    assert(!plan.catchAllEnabled);
    assert(plan.records.length >= 4);
    assert(plan.routingRules.length == 8);
    assert(plan.routingRules[0].fromAddress == "gent-mail@example.org");
    assert(plan.routingRules[1].fromAddress == "antigravity@example.org");
    assert(plan.routingRules[1].forwardTo == "me@example.com");

    auto dry = applyCloudflareRouting("example.org", "me@example.com", "", defaultHarnesses("example.org"), true);
    assert(dry.ok && dry.dryRun && dry.createdAddresses.length == 8);
}
