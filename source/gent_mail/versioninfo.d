module gent_mail.versioninfo;

import std.string : strip;

enum string appName = "Gent Mail";
enum string appId = "gent-mail";
enum string gentMailVersion = import("VERSION").strip;
enum string repoSlug = "dev-centr/gent-mail";
enum string issuesUrl = "https://github.com/dev-centr/gent-mail/issues";
enum string wingetId = "DevCentr.GentMail";

string buildId() @safe pure nothrow
{
    return gentMailVersion;
}

string appVersionLine() @safe pure nothrow
{
    return appName ~ " v" ~ gentMailVersion;
}
