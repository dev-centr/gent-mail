/// Native 3-panel Dew/DUI desktop GUI + headless `--self-test` for Gent Mail.
module gent_mail.gui;

import std.algorithm : clamp, max, min;
import std.conv : to;
import std.file : exists, mkdirRecurse, readText;
import std.path : buildPath;
import std.process : browse;
import std.stdio : stderr, stdout, writefln;
import std.string : strip, toLower;

import app_essentials;
import dew;
import dew.inspect : auditLayout, LayoutIssueKind;
import devcentr.ui : AppThemeOverride, defaultDarkThemeId, defaultLightThemeId, devCentrMagenta, DevCentrSidebarFooter,
    gentMailMagentaAccent, OpenInUniConfigRow, resolvePresetTokens, signalAppReadyFromArgs,
    ThemeSelectorCard, ThemeSelectorOptions, ThemeSyncClient, ThemeSyncMode;
import dui;
import dui.icons_lucide;
import dui.layout.split : clampPaneWidths, ThreePane;
import dui.layout.stack : ButtonWrap, Card, SectionHeader, Separator;
import dui.navigation.deep_link : DeepLinkController, settingAnchor;
import dui.render_settings : RenderingSettingsCard;
import dui.settings_shell : handleSettingsHotkeys, SettingsCategorySpec, SettingsChromeActions, SettingsShell, SettingsShellState;
import dui.updates_diagnostics;

import gent_mail.config;
import gent_mail.dns_wizard;
import gent_mail.email_bridge;
import gent_mail.model;
import gent_mail.report_html;
import gent_mail.server : tryStartBackgroundServer;
import gent_mail.store;
import gent_mail.ui_kit : beginKitBuild, ClickRow, fixIntrinsicSizes, LongCol, ScrollArea_;
import gent_mail.versioninfo;

enum Screen : ubyte
{
    inbox,
    settings,
}

enum SettingsTab : ubyte
{
    appearance,
    email,
    dns,
    updates,
    whatsNew,
}

enum ReaderTab : ubyte
{
    message,
    report,
}

struct GuiState
{
    GentMailConfig cfg;
    MailStore store;
    string dataDir;
    bool serverActive;

    Screen screen = Screen.inbox;
    SettingsTab settingsTab = SettingsTab.email;
    ReaderTab readerTab = ReaderTab.message;

    State!string searchText = State!string("");
    State!string replyDraft = State!string("");
    State!string domainDraft = State!string("");
    State!string destDraft = State!string("");
    State!string portDraft = State!string("47821");
    State!string zoneDraft = State!string("");
    State!bool emailMirror = State!bool(true);
    State!bool autoDeleteInvalidated = State!bool(true);
    State!bool showWhatsNewOnUpdate = State!bool(true);
    State!float leftWidth = State!float(220f);
    State!float rightWidth = State!float(420f);
    State!bool updAutoCheck = State!bool(true);
    State!bool updVerboseLogs = State!bool(false);
    State!int tick = State!int(0);

    string statusFilter = MessageStatus.needsFollowup;
    string harnessFilter;
    string selectedId;
    string statusNotice = "Ready";
    string dnsResultText;
    int dnsStep = 0;

    MailMessage[] messages;
    MailboxCounts counts;
    HarnessAddress[] harnesses;
    WhatsNewRelease[] releases;

    bool isDark = true;
    RenderPolicy renderPolicy;
    SettingsShellState settingsShell;
    AppEssentials essentials;
    DeepLinkController deepLink;
    ThemeSyncClient themeSync;
    void delegate() @trusted onHostInvalidate;
}

private void initThemeSync(ref GuiState st, DuiApp* appPtr = null, void delegate(bool) @trusted onThemeApplied = null) @trusted
{
    if (st.themeSync !is null)
        return;
    AppThemeOverride defOv;
    defOv.appId = "gent-mail";
    defOv.followGlobal = true;
    defOv.chroma = gentMailMagentaAccent(true);
    auto sp = &st;
    st.themeSync = new ThemeSyncClient("gent-mail", defOv,
        (ThemeTokens nextTokens, bool dark, long) @trusted {
            sp.isDark = dark;
            if (appPtr !is null)
            {
                appPtr.theme.setTokens(nextTokens, dark ? ThemeMode.dark : ThemeMode.light, 0f);
                appPtr.dew.windowBackground = nextTokens.colors.windowBackground;
            }
            if (onThemeApplied !is null)
                onThemeApplied(dark);
            if (appPtr !is null)
                appPtr.requestRebuild();
            if (sp.onHostInvalidate !is null)
                sp.onHostInvalidate();
        });
    if (appPtr !is null)
    {
        bool dark;
        auto initToks = st.themeSync.resolveCurrentTokens(dark);
        st.isDark = dark;
        appPtr.theme.setTokens(initToks, dark ? ThemeMode.dark : ThemeMode.light, 0f);
        appPtr.dew.windowBackground = initToks.colors.windowBackground;
    }
}

private ClickHandler makeHarnessNavClick(GuiState* sp, string hid) @trusted
{
    return () @trusted {
        sp.screen = Screen.inbox;
        sp.harnessFilter = sp.harnessFilter == hid ? "" : hid;
        sp.statusFilter = "";
        refreshInbox(*sp);
        sp.tick = sp.tick.value + 1;
    };
}

private ClickHandler makeMessageCardClick(GuiState* sp, string mid) @trusted
{
    return () @trusted {
        sp.selectedId = mid;
        sp.tick = sp.tick.value + 1;
    };
}

private ClickHandler makeJumpSettingClick(GuiState* sp, string target) @trusted
{
    return () @trusted { jumpToSetting(*sp, target); };
}

private ClickHandler makeOpenExternalClick(string url) @trusted
{
    return () @trusted {
        try { browse(url); } catch (Exception) {}
    };
}

private void initEssentials(ref GuiState st) @trusted
{
    if (st.essentials !is null)
        return;
    auto cfgDir = gentMailConfigDir();
    if (!exists(cfgDir))
        mkdirRecurse(cfgDir);
    if (!exists(st.dataDir))
        mkdirRecurse(st.dataDir);
    BuildInfo binfo;
    binfo.appId = appId;
    binfo.appName = appName;
    binfo.appVersion = gentMailVersion;
    binfo.toolkit = "D + dui / dew / tgc";
    binfo.repoSlug = repoSlug;
    binfo.wingetId = wingetId;
    binfo.issuesUrl = issuesUrl;
    binfo.logsDir = buildPath(st.dataDir, "logs");
    binfo.configDir = cfgDir;
    binfo.dataDir = st.dataDir;
    st.essentials = new AppEssentials(binfo, false);
    auto snap = st.essentials.snapshot();
    st.updAutoCheck = snap.autoCheckEnabled;
    st.updVerboseLogs = snap.verboseLogging;
}

private void syncDraftsFromConfig(ref GuiState st) @safe
{
    st.domainDraft = st.cfg.domain;
    st.destDraft = st.cfg.destinationEmail;
    st.portDraft = st.cfg.listenPort.to!string;
    st.zoneDraft = st.cfg.cloudflareZoneId;
    st.emailMirror = st.cfg.emailMirror;
    st.autoDeleteInvalidated = st.cfg.autoDeleteEmailOnInvalidate;
    st.showWhatsNewOnUpdate = st.cfg.showWhatsNewAfterUpdate;
    st.leftWidth = clamp(st.cfg.leftPaneWidth, 170f, 320f);
    st.rightWidth = clamp(st.cfg.centerPaneWidth, 300f, 640f);
    st.isDark = st.cfg.isDark;
}

private void refreshInbox(ref GuiState st) @trusted
{
    if (st.store is null)
        return;
    st.counts = st.store.counts();
    st.harnesses = st.store.listHarnesses();
    MailFilter f;
    f.status = st.statusFilter;
    f.harness = st.harnessFilter;
    f.search = st.searchText.value;
    f.limit = 80;
    st.messages = st.store.listMessages(f);
    if (st.messages.length)
    {
        bool found;
        foreach (ref m; st.messages)
            if (m.id == st.selectedId)
            {
                found = true;
                break;
            }
        if (!found)
            st.selectedId = st.messages[0].id;
    }
    else
    {
        st.selectedId = "";
    }
}

private MailMessage* selectedMessage(ref GuiState st) @trusted
{
    foreach (ref m; st.messages)
        if (m.id == st.selectedId)
            return &m;
    return null;
}

private Widget navItem(string label, int count, bool active, void delegate() @safe onClick,
    const(IconGlyph)* icon = null, string focusKeyStr = null) @trusted
{
    return NavRow(icon, label, active, onClick, focusKeyStr, null, count > 0 ? count.to!string : null);
}

private Widget clickCard(Widget content, bool selected, void delegate() @safe onClick) @trusted
{
    auto box = VStack(content)
        .paddingXY(10, 8)
        .spacing(4)
        .width(Length.percent(100))
        .alignItems(AlignItems.Stretch)
        .focusable()
        .cursor(CursorShape.Pointer)
        .onClick(onClick);
    return hintSurface(box, selected ? SurfaceRole.listRowSelected : SurfaceRole.listRow, false, 8);
}

private string truncatePreview(string text, size_t maxChars = 140) @safe
{
    import std.utf : stride;
    if (!text.length)
        return "";
    char[] flat;
    flat.reserve(min(text.length, maxChars + 8));
    bool prevSpace = false;
    size_t i = 0;
    size_t chars = 0;
    while (i < text.length)
    {
        const ch = text[i];
        if (ch == '\r' || ch == '\n' || ch == '\t' || ch == ' ')
        {
            if (!prevSpace && flat.length)
            {
                flat ~= ' ';
                chars++;
                prevSpace = true;
            }
            i++;
            continue;
        }
        prevSpace = false;
        const step = stride(text, i);
        const end = min(i + step, text.length);
        flat ~= text[i .. end];
        i = end;
        chars++;
        if (chars >= maxChars)
        {
            if (i < text.length)
                flat ~= "…";
            break;
        }
    }
    return flat.idup.strip;
}

private Widget buildTopBar(ref GuiState st, void delegate() @safe onThemeToggle) @trusted
{
    Widget searchBox = st.screen == Screen.settings
        ? Container().width(180).height(30) // Disable conflicting top-bar search while Settings owns Ctrl+F / Ctrl+Shift+F
        : SearchField(st.searchText, "Search...").width(180);
    return HStack(
        Label(appName, LabelStyle.title3).margin(0),
        Badge("v" ~ gentMailVersion, BadgeVariant.accent),
        Spacer(),
        searchBox,
        StyledButton("Inbox", st.screen == Screen.inbox ? ButtonVariant.secondary : ButtonVariant.plain, () @safe {
            st.screen = Screen.inbox;
            st.tick = st.tick.value + 1;
        }).margin(0),
        StyledButton("What's new", st.screen == Screen.settings && st.settingsTab == SettingsTab.whatsNew
            ? ButtonVariant.secondary : ButtonVariant.plain, () @safe {
            st.screen = Screen.settings;
            st.settingsTab = SettingsTab.whatsNew;
            st.settingsShell.selectCategory("whatsNew");
            st.tick = st.tick.value + 1;
        }).margin(0)
    ).spacing(8).paddingXY(12, 8).height(44f).width(Length.percent(100)).alignItems(AlignItems.Center);
}

private Widget buildLeftPane(ref GuiState st) @trusted
{
    Widget[] rows;
    auto sp = &st;
    rows ~= Label("Mailboxes", LabelStyle.caption);
    rows ~= navItem("Follow-ups", st.counts.needsFollowup, st.statusFilter == MessageStatus.needsFollowup && !st.harnessFilter.length, () @safe {
        st.screen = Screen.inbox;
        st.statusFilter = MessageStatus.needsFollowup;
        st.harnessFilter = "";
        refreshInbox(st);
        st.tick = st.tick.value + 1;
    }, lucideSparkles(), "nav:followups");
    rows ~= navItem("All mail", st.counts.total, !st.statusFilter.length && !st.harnessFilter.length, () @safe {
        st.screen = Screen.inbox;
        st.statusFilter = "";
        st.harnessFilter = "";
        refreshInbox(st);
        st.tick = st.tick.value + 1;
    }, lucideLayoutGrid(), "nav:all");
    rows ~= navItem("Replied", st.counts.replied, st.statusFilter == MessageStatus.replied, () @safe {
        st.screen = Screen.inbox;
        st.statusFilter = MessageStatus.replied;
        st.harnessFilter = "";
        refreshInbox(st);
        st.tick = st.tick.value + 1;
    }, lucideCheck(), "nav:replied");
    rows ~= navItem("Invalidated", st.counts.invalidated, st.statusFilter == MessageStatus.invalidated, () @safe {
        st.screen = Screen.inbox;
        st.statusFilter = MessageStatus.invalidated;
        st.harnessFilter = "";
        refreshInbox(st);
        st.tick = st.tick.value + 1;
    }, lucideX(), "nav:invalidated");
    rows ~= navItem("Archived", st.counts.archived, st.statusFilter == MessageStatus.archived, () @safe {
        st.screen = Screen.inbox;
        st.statusFilter = MessageStatus.archived;
        st.harnessFilter = "";
        refreshInbox(st);
        st.tick = st.tick.value + 1;
    }, lucideFolder(), "nav:archived");

    rows ~= Separator(false);
    rows ~= Label("Harnesses", LabelStyle.caption);
    foreach (ref h; st.harnesses)
    {
        auto cnt = st.counts.byHarness.get(h.id, 0);
        rows ~= navItem(h.displayName, cnt, st.harnessFilter == h.id,
            makeHarnessNavClick(sp, h.id), null, "nav:harness:" ~ h.id);
    }

    rows ~= Separator(false);
    rows ~= StyledButton("DNS Setup Wizard", ButtonVariant.bordered, () @safe {
        st.screen = Screen.settings;
        st.settingsTab = SettingsTab.dns;
        st.tick = st.tick.value + 1;
    }).width(Length.percent(100));

    auto navScroll = ScrollArea_("left-nav",
        VStack(rows).spacing(3).paddingXY(10, 6).width(Length.percent(100)).alignItems(AlignItems.Stretch)
    );
    auto footer = DevCentrSidebarFooter(() @safe {
        st.screen = Screen.settings;
        if (st.settingsTab == SettingsTab.whatsNew)
            st.settingsTab = SettingsTab.appearance;
        st.tick = st.tick.value + 1;
    }, st.screen == Screen.settings, "nav:settings");

    return hintSurface(
        VStack(navScroll, footer)
            .spacing(4)
            .paddingXY(0, 8)
            .width(Length.percent(100))
            .height(Length.percent(100))
            .clipContent(true)
            .alignItems(AlignItems.Stretch),
        SurfaceRole.sidebar
    );
}

private Widget buildCenterPane(ref GuiState st) @trusted
{
    Widget[] cards;
    if (!st.messages.length)
    {
        cards ~= Card([
            Label("Inbox clear", LabelStyle.headline),
            Label("No follow-ups match this filter.", LabelStyle.secondary)
        ]);
    }
    else
    {
        auto sp = &st;
        foreach (ref m; st.messages)
        {
            auto mid = m.id;
            bool sel = (mid == st.selectedId);
            auto badgeVar = m.status == MessageStatus.needsFollowup ? BadgeVariant.accent
                : (m.status == MessageStatus.invalidated ? BadgeVariant.outline : BadgeVariant.secondary);
            auto summaryText = truncatePreview(m.summary.length ? m.summary : m.bodyText, 140);
            Widget[] lineWidgets;
            lineWidgets ~= HStack(
                Badge(harnessDisplayName(m.harness), BadgeVariant.secondary),
                Spacer(),
                Badge(m.status, badgeVar)
            ).spacing(6).width(Length.percent(100)).alignItems(AlignItems.Center);
            lineWidgets ~= Label(m.subject.length ? m.subject : "Follow-up", LabelStyle.headline)
                .wrap(true).width(Length.percent(100));
            if (summaryText.length)
                lineWidgets ~= Label(summaryText, LabelStyle.secondary)
                    .wrap(true).width(Length.percent(100));
            if (m.reportId.length)
                lineWidgets ~= Label("HTML report", LabelStyle.caption);

            cards ~= clickCard(
                VStack(lineWidgets).spacing(3).width(Length.percent(100)).alignItems(AlignItems.Stretch),
                sel,
                makeMessageCardClick(sp, mid)
            );
        }
    }
    return ScrollArea_("msg-list", LongCol(cards, 6f).padding(8));
}

private Widget buildReaderPane(ref GuiState st) @trusted
{
    auto pm = selectedMessage(st);
    if (pm is null)
    {
        return VStack(
            Card([
                Label("Select a message", LabelStyle.title3).wrap(true).width(Length.percent(100)),
                Label("Pick a follow-up from the middle stream to inspect its chat deeplink, reply via agent-bus, or preview the attached HTML report.", LabelStyle.secondary)
                    .wrap(true).width(Length.percent(100)),
                ButtonWrap([
                    StyledButton("Open Web 3-Pane", ButtonVariant.secondary, () @trusted {
                        try { browse("http://" ~ st.cfg.listenHost ~ ":" ~ st.cfg.listenPort.to!string ~ "/"); } catch (Exception) {}
                    }),
                    StyledButton("Refresh", ButtonVariant.bordered, () @safe {
                        refreshInbox(st);
                        st.tick = st.tick.value + 1;
                    })
                ], null, 0f, 8f)
            ])
        ).padding(16).width(Length.percent(100)).alignItems(AlignItems.Stretch);
    }

    auto m = *pm;
    Widget[] actionBtns;
    if (m.deeplink.length)
        actionBtns ~= StyledButton("Chat", ButtonVariant.accent, () @trusted {
            try { browse(m.deeplink); } catch (Exception) {}
        });
    if (m.reportUrl.length)
        actionBtns ~= StyledButton("Report", ButtonVariant.secondary, () @trusted {
            try { browse(m.reportUrl); } catch (Exception) {}
        });
    actionBtns ~= StyledButton("Web", ButtonVariant.bordered, () @trusted {
        try { browse("http://" ~ st.cfg.listenHost ~ ":" ~ st.cfg.listenPort.to!string ~ "/"); } catch (Exception) {}
    });
    if (m.status != MessageStatus.invalidated)
        actionBtns ~= StyledButton("Clear", ButtonVariant.bordered, () @safe {
            auto affected = st.store.invalidateConversation(m.conversationId, "Invalidated in desktop GUI");
            int cleaned = 0;
            foreach (ref a; affected)
            {
                auto r = trashMirroredEmail(st.cfg, a, true);
                if (r.ok) cleaned++;
            }
            st.statusNotice = "Invalidated " ~ affected.length.to!string ~ " msg.";
            refreshInbox(st);
            st.tick = st.tick.value + 1;
        });

    auto headerCard = Card([
        HStack(
            Badge(harnessDisplayName(m.harness), BadgeVariant.accent),
            Badge(m.status, BadgeVariant.outline),
            Spacer()
        ).spacing(6).width(Length.percent(100)).alignItems(AlignItems.Center),
        Label(m.subject.length ? m.subject : "Follow-up", LabelStyle.title3).wrap(true).width(Length.percent(100)),
        Label("From: " ~ m.fromAddr, LabelStyle.caption).wrap(true).width(Length.percent(100)),
        ButtonWrap(actionBtns, null, 0f, 6f)
    ]);

    auto tabRow = HStack(
        StyledButton("Message", st.readerTab == ReaderTab.message ? ButtonVariant.secondary : ButtonVariant.plain, () @safe {
            st.readerTab = ReaderTab.message;
            st.tick = st.tick.value + 1;
        }),
        StyledButton("HTML Report", st.readerTab == ReaderTab.report ? ButtonVariant.secondary : ButtonVariant.plain, () @safe {
            st.readerTab = ReaderTab.report;
            st.tick = st.tick.value + 1;
        }),
        Spacer(),
        Label(st.statusNotice, LabelStyle.caption)
    ).spacing(6).width(Length.percent(100)).alignItems(AlignItems.Center);

    Widget contentBody;
    if (st.readerTab == ReaderTab.message)
    {
        Widget[] bodyKids;
        auto mainBodyText = m.summary.length ? m.summary : m.bodyText;
        if (mainBodyText.length)
            bodyKids ~= Label(mainBodyText, LabelStyle.body).wrap(true).width(Length.percent(100));
        if (m.bodyText.length && m.bodyText != m.summary)
            bodyKids ~= Label(m.bodyText, LabelStyle.secondary).wrap(true).width(Length.percent(100));
        if (m.replyText.length)
            bodyKids ~= Alert("Your reply", m.replyText, AlertVariant.info);
        if (m.invalidatedReason.length)
            bodyKids ~= Alert("Invalidated", m.invalidatedReason, AlertVariant.warning);

        bodyKids ~= Separator(false);
        bodyKids ~= Label("Reply via agent-bus", LabelStyle.headline);
        bodyKids ~= boundTextField(st.replyDraft, "Write a short reply...").width(Length.percent(100));
        bodyKids ~= HStack(
            StyledButton("Dry-run", ButtonVariant.bordered, () @safe {
                if (!st.replyDraft.value.strip.length)
                    return;
                auto res = deliverReplyViaAgentBus(st.cfg, m, st.replyDraft.value, true);
                st.statusNotice = res.ok ? "Dry-run ready." : "Error";
                st.tick = st.tick.value + 1;
            }),
            StyledButton("Send reply", ButtonVariant.accent, () @safe {
                auto txt = st.replyDraft.value.strip;
                if (!txt.length)
                    return;
                auto res = deliverReplyViaAgentBus(st.cfg, m, txt, false);
                st.store.recordReply(m.id, txt, res.ok);
                st.replyDraft = "";
                st.statusNotice = res.ok ? "Sent." : "Saved locally.";
                refreshInbox(st);
                st.tick = st.tick.value + 1;
            })
        ).spacing(6).alignItems(AlignItems.Center);
        contentBody = Card(bodyKids);
    }
    else
    {
        Widget[] rptKids;
        if (m.reportPath.length && exists(m.reportPath))
        {
            rptKids ~= HStack(
                Label("Attached HTML Report", LabelStyle.headline).flexGrow(1),
                StyledButton("Open in browser", ButtonVariant.accent, () @trusted {
                    try { browse(m.reportUrl.length ? m.reportUrl : m.reportPath); } catch (Exception) {}
                })
            ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center);
            rptKids ~= Label(m.reportUrl.length ? m.reportUrl : m.reportPath, LabelStyle.caption)
                .wrap(true).width(Length.percent(100));
            auto parsed = parseReportPreview(m.bodyText.length ? m.bodyText : m.summary);
            foreach (ref sec; parsed)
            {
                if (sec.kind == "h1") rptKids ~= Label(sec.text, LabelStyle.title2).wrap(true).width(Length.percent(100));
                else if (sec.kind == "h2") rptKids ~= Label(sec.text, LabelStyle.title3).wrap(true).width(Length.percent(100));
                else if (sec.kind == "h3") rptKids ~= Label(sec.text, LabelStyle.headline).wrap(true).width(Length.percent(100));
                else if (sec.kind == "quote") rptKids ~= Alert("Note", sec.text, AlertVariant.info);
                else if (sec.kind == "list")
                {
                    foreach (it; sec.items)
                        rptKids ~= Label("• " ~ it, LabelStyle.body).wrap(true).width(Length.percent(100));
                }
                else if (sec.kind == "code")
                    rptKids ~= Alert("Snippet", sec.text, AlertVariant.info);
                else
                    rptKids ~= Label(sec.text, LabelStyle.body).wrap(true).width(Length.percent(100));
            }
        }
        else
        {
            rptKids ~= Label("No standalone HTML report attached to this message.", LabelStyle.secondary)
                .wrap(true).width(Length.percent(100));
        }
        contentBody = Card(rptKids);
    }

    return ScrollArea_("reader-scroll",
        VStack(headerCard, tabRow, contentBody)
            .spacing(12).padding(14).width(Length.percent(100)).alignItems(AlignItems.Stretch)
    );
}

private Widget buildSettingsEmailTab(ref GuiState st) @trusted
{
    auto mirrorCard = settingAnchor(st.deepLink, "settings.email.mirror", Card([
        SectionHeader("Email Mirroring & Invalidation"),
        Label("Mirror follow-up summaries to your inbox and clear stale messages when a later turn resolves them.", LabelStyle.secondary)
            .wrap(true).width(Length.percent(100)),
        SwitchControl(st.emailMirror, "Mirror follow-ups to external email"),
        SwitchControl(st.autoDeleteInvalidated, "Trash mirrored emails when invalidated"),
        VStack(
            Label("Domain", LabelStyle.headline),
            boundTextField(st.domainDraft, "example.com").width(Length.percent(100))
        ).spacing(4).width(Length.percent(100)).alignItems(AlignItems.Stretch),
        VStack(
            Label("Destination Email", LabelStyle.headline),
            boundTextField(st.destDraft, "you@example.com").width(Length.percent(100))
        ).spacing(4).width(Length.percent(100)).alignItems(AlignItems.Stretch),
        ButtonWrap([
            StyledButton("Provider: " ~ st.cfg.emailProvider, ButtonVariant.bordered, () @safe {
                if (st.cfg.emailProvider == "local-only") st.cfg.emailProvider = "gmail-cli";
                else if (st.cfg.emailProvider == "gmail-cli") st.cfg.emailProvider = "cloudflare-email";
                else st.cfg.emailProvider = "local-only";
                st.tick = st.tick.value + 1;
            }),
            StyledButton("Save email settings", ButtonVariant.accent, () @safe {
                st.cfg.domain = st.domainDraft.value.strip;
                st.cfg.destinationEmail = st.destDraft.value.strip;
                st.cfg.emailMirror = st.emailMirror.value;
                st.cfg.autoDeleteEmailOnInvalidate = st.autoDeleteInvalidated.value;
                st.cfg.harnesses = defaultHarnesses(st.cfg.domain);
                saveConfig(st.cfg);
                if (st.store !is null)
                    st.store.seedHarnesses(st.cfg.harnesses);
                refreshInbox(st);
                st.statusNotice = "Saved settings to config.kdl.";
                st.tick = st.tick.value + 1;
            })
        ], null, 0f, 8f)
    ]));

    auto srvCard = settingAnchor(st.deepLink, "settings.server.port", Card([
        SectionHeader("Loopback HTML Report Server"),
        Label("Serves the three-panel web app, JSON API, and standalone HTML reports locally.", LabelStyle.secondary)
            .wrap(true).width(Length.percent(100)),
        HStack(
            Label("Listen Port", LabelStyle.headline).width(150),
            boundTextField(st.portDraft, "47821").width(140),
            Spacer(),
            Badge(st.serverActive ? "Running" : "Idle", st.serverActive ? BadgeVariant.accent : BadgeVariant.secondary)
        ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center),
        ButtonWrap([
            StyledButton("Save port", ButtonVariant.bordered, () @safe {
                try
                {
                    auto p = st.portDraft.value.strip.to!int;
                    if (p > 1024 && p <= 65535)
                    {
                        st.cfg.listenPort = cast(ushort) p;
                        saveConfig(st.cfg);
                        st.statusNotice = "Updated listen port (restart serve to bind).";
                    }
                }
                catch (Exception) {}
                st.tick = st.tick.value + 1;
            }),
            StyledButton("Open web app", ButtonVariant.secondary, () @trusted {
                try { browse("http://" ~ st.cfg.listenHost ~ ":" ~ st.cfg.listenPort.to!string ~ "/"); } catch (Exception) {}
            })
        ], null, 0f, 8f)
    ]));

    return VStack(mirrorCard, srvCard).spacing(12).width(Length.percent(100)).alignItems(AlignItems.Stretch);
}

private Widget buildSettingsDnsTab(ref GuiState st) @trusted
{
    auto plan = buildDnsPlan(st.domainDraft.value, st.destDraft.value, st.cfg.dnsProvider, st.cfg.harnesses);

    Widget[] wizardKids;
    wizardKids ~= SectionHeader("DNS & Email Routing Wizard", Badge("No catch-all", BadgeVariant.outline));

    wizardKids ~= ButtonWrap([
        StyledButton("Cloudflare (Own Domain)", st.cfg.dnsProvider == "cloudflare" ? ButtonVariant.accent : ButtonVariant.bordered, () @safe {
            st.cfg.dnsProvider = "cloudflare";
            st.tick = st.tick.value + 1;
        }),
        StyledButton("Generic DNS (Own Domain)", st.cfg.dnsProvider == "generic" ? ButtonVariant.accent : ButtonVariant.bordered, () @safe {
            st.cfg.dnsProvider = "generic";
            st.tick = st.tick.value + 1;
        }),
        StyledButton("DevCentr Managed Subdomain", st.cfg.dnsProvider == "devcentr-managed" ? ButtonVariant.accent : ButtonVariant.bordered, () @safe {
            st.cfg.dnsProvider = "devcentr-managed";
            st.tick = st.tick.value + 1;
        })
    ], null, 0f, 8f);

    if (st.cfg.dnsProvider == "devcentr-managed")
    {
        wizardKids ~= Alert("Zero DNS setup (paid service)",
            "Skip Cloudflare entirely with <harness>@<slug>.users.devcentr.org hosted on DevCentr. MX, SPF, DKIM, and DMARC are managed for you.",
            AlertVariant.info);
        wizardKids ~= ButtonWrap([
            StyledButton("View managed plans", ButtonVariant.accent, () @trusted {
                try { browse("https://devcentr.org/gent-mail#pricing"); } catch (Exception) {}
            })
        ], null, 0f, 8f);
    }
    else
    {
        wizardKids ~= VStack(
            Label("Cloudflare Zone ID", LabelStyle.headline),
            boundTextField(st.zoneDraft, "optional zone id").width(Length.percent(100))
        ).spacing(4).width(Length.percent(100)).alignItems(AlignItems.Stretch);

        wizardKids ~= Label("Required DNS records (tokens are read only from CLOUDFLARE_API_TOKEN):", LabelStyle.caption)
            .wrap(true).width(Length.percent(100));
        foreach (ref r; plan.records)
        {
            wizardKids ~= Label(r.type ~ "  " ~ r.name ~ "  ->  " ~ r.value, LabelStyle.secondary)
                .wrap(true).width(Length.percent(100));
        }
        wizardKids ~= Separator(false);
        wizardKids ~= Label("Explicit literal forwarding rules (never enables catch-all):", LabelStyle.caption)
            .wrap(true).width(Length.percent(100));
        foreach (ref rr; plan.routingRules)
        {
            wizardKids ~= Label(rr.fromAddress ~ "  ->  " ~ rr.forwardTo, LabelStyle.body)
                .wrap(true).width(Length.percent(100));
        }
        wizardKids ~= ButtonWrap([
            StyledButton("Check Cloudflare live", ButtonVariant.bordered, () @safe {
                st.cfg.cloudflareZoneId = st.zoneDraft.value.strip;
                auto chk = checkCloudflareDns(st.domainDraft.value, st.cfg.cloudflareZoneId, st.cfg.harnesses);
                st.dnsResultText = chk.message;
                st.tick = st.tick.value + 1;
            }),
            StyledButton("Preview apply", ButtonVariant.secondary, () @safe {
                auto dry = applyCloudflareRouting(st.domainDraft.value, st.destDraft.value, st.zoneDraft.value.strip, st.cfg.harnesses, true);
                st.dnsResultText = dry.message;
                st.tick = st.tick.value + 1;
            })
        ], null, 0f, 8f);
    }

    if (st.dnsResultText.length)
        wizardKids ~= Alert("DNS Status", st.dnsResultText, AlertVariant.info);

    return settingAnchor(st.deepLink, "settings.dns.wizard", Card(wizardKids));
}

private Widget buildSettingsUpdatesTab(ref GuiState st) @trusted
{
    initEssentials(st);
    auto snap = st.essentials.snapshot();
    if (snap.autoCheckEnabled != st.updAutoCheck.value)
        st.essentials.setAutoCheck(st.updAutoCheck.value);
    if (snap.verboseLogging != st.updVerboseLogs.value)
        st.essentials.setVerboseLogging(st.updVerboseLogs.value);

    UpdatesDiagnosticsModel m;
    m.appName = snap.appName;
    m.currentVersion = snap.currentVersion;
    m.buildId = snap.buildId;
    m.installChannel = snap.installChannel;
    m.updatePolicy = snap.updatePolicy;
    m.updateStatus = snap.updateStatus;
    m.statusMessage = snap.statusMessage;
    m.latestVersion = snap.latestVersion;
    m.managedCommand = snap.managedCommand;
    m.releaseNotesUrl = snap.releaseNotesUrl;
    m.canApply = snap.canApply;
    m.busy = snap.busy;
    m.osVersion = snap.osVersion;
    m.toolkit = snap.toolkit;
    m.daemonStatus = st.serverActive ? "loopback server active" : "standalone";
    m.configDir = snap.configDir;
    m.dataDir = snap.dataDir;
    m.executablePath = snap.executablePath;
    m.logFilePath = snap.logFilePath;
    m.logsDir = snap.logsDir;

    UpdatesDiagnosticsActions act;
    auto ess = st.essentials;
    act.onCheckForUpdates = () @trusted { ess.checkForUpdates(); st.tick = st.tick.value + 1; };
    act.onCopyDebugInfo = () @trusted { ess.copyDebugInfo(); st.tick = st.tick.value + 1; };
    act.onExportDebugDump = () @trusted { ess.exportDebugDumpFile(); st.tick = st.tick.value + 1; };
    act.onOpenLogFile = () @trusted { ess.openLogFile(); };
    act.onOpenLogsFolder = () @trusted { ess.openLogsFolder(); };
    act.onOpenReleaseNotes = () @trusted {
        try { browse("https://github.com/dev-centr/gent-mail/releases/latest"); } catch (Exception) {}
    };

    return UpdatesDiagnosticsSection(m, act, st.updAutoCheck, st.updVerboseLogs, &st.deepLink);
}

private void jumpToSetting(ref GuiState st, string targetId) @safe
{
    st.deepLink.jumpTo(targetId, () @safe {
        st.screen = Screen.settings;
        if (targetId == "settings.appearance" || targetId == "settings.rendering")
            st.settingsTab = SettingsTab.appearance;
        else if (targetId == "settings.dns.wizard")
            st.settingsTab = SettingsTab.dns;
        else if (targetId == "settings.updates" || targetId == "settings.debug" || targetId == "settings.logs")
            st.settingsTab = SettingsTab.updates;
        else
            st.settingsTab = SettingsTab.email;
    });
    st.tick = st.tick.value + 1;
}

private Widget buildSettingsWhatsNewTab(ref GuiState st) @trusted
{
    if (!st.releases.length)
        st.releases = loadWhatsNewReleases();
    auto rel = st.releases.length ? st.releases[0] : WhatsNewRelease(gentMailVersion, "Initial release.", "GitHub", "https://github.com/dev-centr/gent-mail/releases");

    Widget[] kids;
    kids ~= Card([
        Label(appName ~ " " ~ rel.versionText, LabelStyle.caption),
        Label("What's new in " ~ rel.versionText, LabelStyle.title2),
        Label(rel.summary, LabelStyle.body).wrap(true).width(Length.percent(100)),
        SwitchControl(st.showWhatsNewOnUpdate, "Show What's new after updates")
    ]);

    foreach (ref it; rel.items)
    {
        auto target = it.settingTarget;
        auto sp = &st;
        Widget[] itemKids;
        itemKids ~= HStack(
            Badge(it.icon, BadgeVariant.accent),
            Label(it.title, LabelStyle.headline).wrap(true).flexGrow(1)
        ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center);
        itemKids ~= Label(it.body, LabelStyle.secondary).wrap(true).width(Length.percent(100));
        if (target.length)
        {
            itemKids ~= ButtonWrap([
                StyledButton(it.actionLabel.length ? it.actionLabel : "Open this setting", ButtonVariant.bordered,
                    makeJumpSettingClick(sp, target))
            ], null, 0f, 8f);
        }
        kids ~= Card(itemKids);
    }

    if (rel.fullNotesUrl.length)
    {
        kids ~= ButtonWrap([
            StyledButton("Read the full release notes on " ~ (rel.fullNotesHost.length ? rel.fullNotesHost : "GitHub"),
                ButtonVariant.plain, makeOpenExternalClick(rel.fullNotesUrl))
        ], null, 0f, 8f);
    }

    return VStack(kids).spacing(12).width(Length.percent(100)).alignItems(AlignItems.Stretch);
}

private Widget buildSettingsAppearanceTab(ref GuiState st, float availW = 680f) @trusted
{
    initThemeSync(st);
    ThemeSelectorOptions sopts;
    sopts.showFullPaletteByDefault = false;
    sopts.accentLabel = "Accent Color";
    sopts.maxWidth = availW;
    return VStack(
        ThemeSelectorCard(st.themeSync, sopts, () @trusted { st.tick = st.tick.value + 1; }),
        RenderingSettingsCard(st.renderPolicy, (RenderPolicy next) @trusted {
            st.renderPolicy = next;
            st.tick = st.tick.value + 1;
        }, &st.deepLink, "settings.rendering", availW)
    ).spacing(12).width(Length.percent(100)).alignItems(AlignItems.Stretch);
}

private SettingsTab settingsTabFromId(string id) @safe pure nothrow
{
    switch (id)
    {
    case "appearance": return SettingsTab.appearance;
    case "email": return SettingsTab.email;
    case "dns": return SettingsTab.dns;
    case "updates": return SettingsTab.updates;
    case "whatsNew": return SettingsTab.whatsNew;
    default: return SettingsTab.appearance;
    }
}

private string settingsIdFromTab(SettingsTab t) @safe pure nothrow
{
    final switch (t)
    {
    case SettingsTab.appearance: return "appearance";
    case SettingsTab.email: return "email";
    case SettingsTab.dns: return "dns";
    case SettingsTab.updates: return "updates";
    case SettingsTab.whatsNew: return "whatsNew";
    }
}

private Widget buildSettingsScreen(ref GuiState st, float viewW = 1280f, void delegate() @safe onThemeToggle = null) @trusted
{
    static immutable SettingsCategorySpec[5] cats = [
        SettingsCategorySpec("appearance", "Appearance", "Themes, accents, and 2D/font rendering.", null, "Find appearance settings…"),
        SettingsCategorySpec("email", "Email & Harnesses", "Mirroring, invalidation, and loopback server port.", null, "Filter email settings…"),
        SettingsCategorySpec("dns", "DNS Setup Wizard", "Cloudflare and explicit literal forwarding rules.", null, "Filter DNS settings…"),
        SettingsCategorySpec("updates", "Updates & Diagnostics", "Version, updates, debug info, and logs.", null, "Filter updates settings…"),
        SettingsCategorySpec("whatsNew", "What's new", "Release highlights for Gent Mail.", null, "Filter highlights…"),
    ];
    st.settingsShell.activeCategoryId = settingsIdFromTab(st.settingsTab);
    const float bodyAvailW = max(320f, viewW - 236f - 64f);

    Widget body;
    final switch (st.settingsTab)
    {
    case SettingsTab.appearance: body = buildSettingsAppearanceTab(st, bodyAvailW); break;
    case SettingsTab.email: body = buildSettingsEmailTab(st); break;
    case SettingsTab.dns: body = buildSettingsDnsTab(st); break;
    case SettingsTab.updates: body = buildSettingsUpdatesTab(st); break;
    case SettingsTab.whatsNew: body = buildSettingsWhatsNewTab(st); break;
    }

    SettingsChromeActions acts;
    acts.onBack = () @safe {
        st.screen = Screen.inbox;
        st.tick = st.tick.value + 1;
    };
    acts.backLabel = "Back to Inbox";
    acts.onOpenUniConfig = () @trusted {
        const cfgPath = buildPath(gentMailConfigDir(), "config.kdl");
        try { browse(cfgPath); } catch (Exception) {}
    };
    acts.onToggleLightDark = onThemeToggle;
    acts.isDark = st.isDark;
    acts.title = "Settings";
    acts.appBadge = "Gent Mail";

    return SettingsShell(cats[], st.settingsShell, body, acts, (string catId) @safe {
        if (catId.length)
            st.settingsTab = settingsTabFromId(catId);
        st.tick = st.tick.value + 1;
    }, null, 236f, true, true);
}

private Widget buildRoot(ref GuiState st, float viewW, void delegate() @safe onThemeToggle) @trusted
{
    beginKitBuild(viewW);
    auto topBar = buildTopBar(st, onThemeToggle);
    Widget mainBody;
    if (st.screen == Screen.inbox)
    {
        float lw = st.leftWidth.value;
        float rw = st.rightWidth.value;
        clampPaneWidths(viewW, lw, rw, 170f, 300f, 300f, 640f, 260f);
        st.leftWidth = lw;
        st.rightWidth = rw;
        mainBody = ThreePane("gent-mail-3pane",
            buildLeftPane(st),
            buildCenterPane(st),
            buildReaderPane(st),
            st.leftWidth,
            st.rightWidth,
            170f, 300f, 300f, 640f, 260f
        );
    }
    else
    {
        mainBody = buildSettingsScreen(st, viewW, onThemeToggle);
    }
    return VStack(topBar, Separator(false), mainBody)
        .width(Length.percent(100))
        .height(Length.percent(100))
        .alignItems(AlignItems.Stretch);
}

/// Run headless Dew/DUI layout audit across Inbox + all 5 Settings tabs in light/dark/narrow modes.
int runSelfTest() @trusted
{
    version (Windows)
    {
        import gent_mail.win32_host : installGdiTextMeasure;
        installGdiTextMeasure();
    }

    GuiState st;
    st.cfg = loadConfig();
    st.dataDir = gentMailDataDir();
    st.store = new MailStore(":memory:");
    scope (exit) st.store.close();
    st.store.seedHarnesses(defaultHarnesses("example.org"));
    MailMessage demo;
    demo.conversationId = "conv-demo";
    demo.harness = "agy";
    demo.fromAddr = "antigravity@very-long-subdomain.example.org";
    demo.toAddr = "me@example.com";
    demo.subject = "Verify Gent Mail launch tint and long container wrapping across narrow panes";
    demo.summary = "Follow-ups stay concise here while detailed plans live in standalone HTML reports with long URLs and multi-line descriptions.";
    demo.bodyText = "# Welcome to Gent Mail\n\nEverything is ready and every paragraph should wrap cleanly inside its card without overflowing.\n\n- Inbox active with layout-aware wrapping enabled\n- DNS wizard ready with explicit literal forwarding rules\n";
    demo.needsFollowup = true;
    demo.reportId = "rpt-demo";
    demo.reportUrl = "http://127.0.0.1:47821/reports/rpt-demo-very-long-report-identifier-for-wrapping-audit.html";
    demo.reportPath = `C:\Users\demo\AppData\Local\DevCentr\GentMail\data\reports\rpt-demo.html`;
    st.store.insertMessage(demo);
    syncDraftsFromConfig(st);
    refreshInbox(st);

    DuiApp app;
    auto sp = &st;
    auto ap = &app;
    // Mirror launchGui() order: initThemeSync BEFORE app.init() and confirm tint survives.
    initThemeSync(st, ap);
    app.init((ref UiBuilder ui) @trusted {
        return buildRoot(*sp, ap.dew.width > 0 ? ap.dew.width : 1280f, () @safe {
            sp.isDark = !sp.isDark;
            ap.theme.setMode(sp.isDark ? ThemeMode.dark : ThemeMode.light);
            sp.tick = sp.tick.value + 1;
        });
    }, null);

    int totalIssues = 0;
    if (!app.theme.current.chroma.enabled || app.theme.current.chroma.chroma != devCentrMagenta)
    {
        stderr.writefln("[SELF-TEST launch-tint] FAILED: enabled=%s rgb=(%d,%d,%d)",
            app.theme.current.chroma.enabled,
            app.theme.current.chroma.chroma.r,
            app.theme.current.chroma.chroma.g,
            app.theme.current.chroma.chroma.b);
        totalIssues++;
    }
    else
    {
        writefln("self-test %-24s ok (rgb=%d,%d,%d)", "launch-tint",
            app.theme.current.chroma.chroma.r,
            app.theme.current.chroma.chroma.g,
            app.theme.current.chroma.chroma.b);
    }

    struct ViewCase
    {
        string name;
        Screen scr;
        SettingsTab tab;
        ReaderTab rtab;
        bool dark;
        float w;
        float h;
        bool emptySel = false;
    }
    ViewCase[] cases = [
        ViewCase("inbox-dark-1280", Screen.inbox, SettingsTab.appearance, ReaderTab.message, true, 1280f, 820f),
        ViewCase("inbox-light-960", Screen.inbox, SettingsTab.appearance, ReaderTab.message, false, 960f, 640f),
        ViewCase("inbox-report-960", Screen.inbox, SettingsTab.appearance, ReaderTab.report, true, 960f, 640f),
        ViewCase("inbox-empty-960", Screen.inbox, SettingsTab.appearance, ReaderTab.message, true, 960f, 640f, true),
        ViewCase("settings-appear-dark", Screen.settings, SettingsTab.appearance, ReaderTab.message, true, 1280f, 820f),
        ViewCase("settings-appear-760", Screen.settings, SettingsTab.appearance, ReaderTab.message, true, 760f, 640f),
        ViewCase("settings-email-dark", Screen.settings, SettingsTab.email, ReaderTab.message, true, 1280f, 820f),
        ViewCase("settings-email-760", Screen.settings, SettingsTab.email, ReaderTab.message, true, 760f, 640f),
        ViewCase("settings-dns-light", Screen.settings, SettingsTab.dns, ReaderTab.message, false, 1280f, 820f),
        ViewCase("settings-dns-760", Screen.settings, SettingsTab.dns, ReaderTab.message, true, 760f, 640f),
        ViewCase("settings-updates-dark", Screen.settings, SettingsTab.updates, ReaderTab.message, true, 1280f, 820f),
        ViewCase("settings-updates-760", Screen.settings, SettingsTab.updates, ReaderTab.message, true, 760f, 640f),
        ViewCase("settings-whatsnew-light", Screen.settings, SettingsTab.whatsNew, ReaderTab.message, false, 1280f, 820f),
        ViewCase("settings-whatsnew-760", Screen.settings, SettingsTab.whatsNew, ReaderTab.message, true, 760f, 640f),
    ];

    foreach (c; cases)
    {
        st.screen = c.scr;
        st.settingsTab = c.tab;
        st.readerTab = c.rtab;
        st.isDark = c.dark;
        st.selectedId = c.emptySel ? "" : (st.messages.length ? st.messages[0].id : "");
        app.theme.setMode(c.dark ? ThemeMode.dark : ThemeMode.light);
        app.dew.syncFromFramebuffer(cast(uint) c.w, cast(uint) c.h, ScaleFactor(1, 1));
        app.requestRebuild();
        app.rebuild();
        fixIntrinsicSizes(app.dew.ui.store, app.dew.root);
        layoutTree(app.dew.ui.store, app.dew.root, app.dew.width, app.dew.height);
        app.frame(0);
        auto rep = auditLayout(app.dew.ui.store, app.dew.root, app.dew.list);
        int severe = 0;
        foreach (iss; rep)
        {
            if (iss.kind == LayoutIssueKind.textOverflowRight
                || iss.kind == LayoutIssueKind.textOverflowBottom
                || iss.kind == LayoutIssueKind.childOverflowParent
                || iss.kind == LayoutIssueKind.zeroSizedVisible)
            {
                severe++;
                stderr.writefln("[SELF-TEST %s] %s (%s)", c.name, iss.detail, iss.kind);
            }
        }
        totalIssues += severe;
        writefln("self-test %-24s issues=%d (severe=%d)", c.name, rep.length, severe);
    }
    stdout.flush();
    return totalIssues == 0 ? 0 : 1;
}

int dumpVisualShots(string outDir) @trusted
{
    version (Windows)
    {
        import dew.screenshot : encodeRgbaToPng;
        import gent_mail.win32_host : GdiBackend;
        import std.file : mkdirRecurse, write;

        mkdirRecurse(outDir);

        GuiState st;
        st.cfg = loadConfig();
        st.dataDir = gentMailDataDir();
        st.store = new MailStore(":memory:");
        scope (exit) st.store.close();
        st.store.seedHarnesses(defaultHarnesses("example.org"));
        MailMessage demo;
        demo.conversationId = "conv-demo";
        demo.harness = "agy";
        demo.fromAddr = "antigravity@example.org";
        demo.toAddr = "me@example.com";
        demo.subject = "Verify Gent Mail visual polish";
        demo.summary = "Crisp magnifying glass search icon, no :47821 tag, and SettingsShell.";
        demo.bodyText = "# Welcome\n\nAll visual updates are live.\n";
        demo.needsFollowup = true;
        demo.reportId = "rpt-demo";
        demo.reportUrl = "http://127.0.0.1:47821/reports/rpt-demo.html";
        st.store.insertMessage(demo);
        syncDraftsFromConfig(st);
        refreshInbox(st);

        auto backend = new GdiBackend();
        DuiApp app;
        auto sp = &st;
        auto ap = &app;
        app.init((ref UiBuilder ui) @trusted {
            auto root = buildRoot(*sp, ap.dew.width > 0 ? ap.dew.width : 1280f, () @safe {
                sp.isDark = !sp.isDark;
                ap.theme.setMode(sp.isDark ? ThemeMode.dark : ThemeMode.light);
                sp.tick = sp.tick.value + 1;
            });
            return root;
        }, backend);
        initThemeSync(st, ap);

        void snap(string name, Screen scr, SettingsTab tab, bool dark, float w, float h, bool focusTheme = false, bool emptySel = false)
        {
            st.screen = scr;
            st.settingsTab = tab;
            st.isDark = dark;
            st.selectedId = emptySel ? "" : (st.messages.length ? st.messages[0].id : "");
            app.theme.setMode(dark ? ThemeMode.dark : ThemeMode.light);
            if (st.themeSync !is null)
                app.theme.setTokens(resolvePresetTokens(
                    dark ? defaultDarkThemeId : defaultLightThemeId, dark, gentMailMagentaAccent(true)),
                    dark ? ThemeMode.dark : ThemeMode.light, 0f);
            app.dew.syncFromFramebuffer(cast(uint) w, cast(uint) h, ScaleFactor(1, 1));
            backend.resize(cast(uint) w, cast(uint) h);
            app.requestRebuild();
            app.rebuild();
            fixIntrinsicSizes(app.dew.ui.store, app.dew.root);
            layoutTree(app.dew.ui.store, app.dew.root, w, h);
            if (focusTheme)
            {
                app.dew.pointers.focusVisible = true;
                foreach (i, ref n; app.dew.ui.store.nodes)
                    if (n.focusable && n.kind == NodeKind.HStack && n.h == 28f)
                    {
                        app.dew.focus(NodeId(cast(uint) i), true);
                        break;
                    }
            }
            else
            {
                app.dew.pointers.focusVisible = false;
            }
            backend.clearColor = app.theme.current.colors.windowBackground;
            app.frame(0);
            ubyte[] rgba;
            uint pw, ph;
            if (backend.captureRgba(rgba, pw, ph))
            {
                auto p = buildPath(outDir, name);
                write(p, encodeRgbaToPng(rgba, pw, ph));
                writefln("shot: %s (%dx%d)", p, pw, ph);
            }
        }

        snap("gentmail_inbox_dark.png", Screen.inbox, SettingsTab.appearance, true, 1280f, 820f);
        snap("gentmail_inbox_empty_dark.png", Screen.inbox, SettingsTab.appearance, true, 1280f, 820f, false, true);
        snap("gentmail_settings_appear_dark.png", Screen.settings, SettingsTab.appearance, true, 1280f, 820f, true);
        snap("gentmail_settings_appear_light.png", Screen.settings, SettingsTab.appearance, false, 1280f, 820f);
        snap("gentmail_settings_email_narrow_dark.png", Screen.settings, SettingsTab.email, true, 760f, 640f);
        snap("gentmail_settings_dns_narrow_dark.png", Screen.settings, SettingsTab.dns, true, 760f, 640f);
        snap("gentmail_settings_updates_narrow_dark.png", Screen.settings, SettingsTab.updates, true, 760f, 640f);
        snap("gentmail_settings_whatsnew_narrow_dark.png", Screen.settings, SettingsTab.whatsNew, true, 760f, 640f);
        stdout.flush();
        return 0;
    }
    else
    {
        return 1;
    }
}

int launchGui() @trusted
{
    version (Windows)
    {
        version (GentMailWindowed)
        {
            import gent_mail.win32_host : systemPrefersDark, Win32HostWindow;

            GuiState st;
            st.cfg = loadConfig();
            st.dataDir = gentMailDataDir();
            auto dbPath = buildPath(st.dataDir, "mailbox.db");
            st.store = new MailStore(dbPath);
            scope (exit) st.store.close();
            st.store.seedHarnesses(st.cfg.harnesses);
            st.serverActive = tryStartBackgroundServer(st.cfg, dbPath, st.dataDir);
            st.releases = loadWhatsNewReleases();
            syncDraftsFromConfig(st);

            // Fresh install silently records current version; upgrade opens What's new once.
            if (!st.cfg.lastSeenChangelogVersion.length)
            {
                st.cfg.lastSeenChangelogVersion = gentMailVersion;
                saveConfig(st.cfg);
            }
            else if (st.cfg.showWhatsNewAfterUpdate && st.cfg.lastSeenChangelogVersion != gentMailVersion)
            {
                st.screen = Screen.settings;
                st.settingsTab = SettingsTab.whatsNew;
                st.cfg.lastSeenChangelogVersion = gentMailVersion;
                saveConfig(st.cfg);
            }

            if (!st.cfg.hasThemeOverride)
                st.isDark = systemPrefersDark();

            refreshInbox(st);

            DuiApp app;
            auto sp = &st;
            auto ap = &app;
            auto host = new Win32HostWindow(ap);
            st.onHostInvalidate = () @trusted { host.invalidate(); };
            initThemeSync(st, ap, (bool dark) @trusted {
                sp.cfg.isDark = dark;
                host.syncThemeChrome();
                ap.requestRebuild();
            });
            app.init((ref UiBuilder ui) @trusted {
                auto root = buildRoot(*sp, ap.dew.width > 0 ? ap.dew.width : 1280f, () @safe {
                    if (sp.themeSync !is null)
                        sp.themeSync.toggleGlobalLightDark();
                    else
                    {
                        sp.isDark = !sp.isDark;
                        ap.theme.setMode(sp.isDark ? ThemeMode.dark : ThemeMode.light);
                    }
                    sp.tick = sp.tick.value + 1;
                });
                fixIntrinsicSizes(ap.dew.ui.store, root.id);
                return root;
            }, null);
            if (st.themeSync !is null)
            {
                bool initDark;
                auto initToks = st.themeSync.resolveCurrentTokens(initDark);
                st.isDark = initDark;
                ap.theme.setTokens(initToks, initDark ? ThemeMode.dark : ThemeMode.light, 0f);
                ap.dew.windowBackground = initToks.colors.windowBackground;
            }
            host.onKeyPre = (KeyEvent ev) @trusted {
                if (sp.screen == Screen.settings)
                {
                    return handleSettingsHotkeys(ev, sp.settingsShell, (string fk) @safe {
                        foreach (i, ref n; ap.dew.ui.store.nodes)
                            if (n.focusKey == fk)
                            {
                                ap.dew.focus(NodeId(cast(uint) i), true);
                                return;
                            }
                    }, () @safe {
                        sp.screen = Screen.inbox;
                        sp.tick = sp.tick.value + 1;
                    });
                }
                return false;
            };
            host.onCustomMessage = (uint msg) @trusted {
                return sp.themeSync !is null && sp.themeSync.handleWin32Message(msg);
            };
            host.onSystemTheme = (bool dark) @trusted {
                if (sp.themeSync !is null && sp.themeSync.store.global.mode == ThemeSyncMode.system)
                    sp.themeSync.handleWin32Message(0x001A);
            };
            if (!host.create(appName, 1280, 820))
                return 1;
            host.show();
            import core.runtime : Runtime;
            signalAppReadyFromArgs(Runtime.args);
            return host.run();
        }
        else
        {
            stderr.writeln("This build does not include the native desktop GUI. Rebuild with `-c windowed`.");
            return 1;
        }
    }
    else
    {
        stderr.writeln("This build does not include the native desktop GUI. Rebuild with `-c windowed`.");
        return 1;
    }
}
