/// Native 3-panel Dew/DUI desktop GUI + headless `--self-test` for Gent Mail v0.5.0.
/// Features source-conversation buckets with customizable character personas,
/// simulated mail-piece topic cards (title-first + randomized icon fallback),
/// drag-and-drop topic merge & multi-topic reference composer, structured 3-layer
/// email reading (`Activity Log` before `Ending Boilerplate`), Antigravity-style
/// file/diff chips, context-locked live report viewer, Typst PDF export, and
/// configurable window backdrop styles.
module gent_mail.gui;

import std.algorithm : canFind, clamp, max, min;
import std.conv : to;
import std.file : exists, mkdirRecurse;
import std.format : format;
import std.path : buildPath;
import std.process : browse;
import std.stdio : stderr, stdout, writefln;
import std.string : strip, toLower;

import app_essentials;
import dew;
import dew.inspect : auditLayout, LayoutIssueKind;
import devcentr.ui : AppThemeOverride, defaultDarkThemeId, defaultLightThemeId, devCentrMagenta, DevCentrSidebarFooter,
    gentMailMagentaAccent, resolvePresetTokens, signalAppReadyFromArgs,
    ThemeSelectorCard, ThemeSelectorOptions, ThemeSyncClient, ThemeSyncMode;
import dui;
import dui.backdrop_settings : BackdropSettingsCard;
import dui.gesture : GestureEvent, GestureKind, onGesture;
import dui.icons_lucide;
import dui.layout.chrome : WindowCaptionButtons;
import dui.layout.disclosure : Expander;
import dui.layout.split : clampPaneWidths, SplitPane, ThreePane;
import dui.layout.stack : ButtonWrap, Card, EdgeAccentCard, SectionHeader, Separator;
import dui.navigation.deep_link : DeepLinkController, settingAnchor;
import dui.navigation.sidebar : buildSidebarHoverFlyout, CollapsibleSidebar, SidebarActionItem, SidebarEntry, SidebarGroup;
import dui.render_settings : RenderingSettingsCard;
import dui.settings_shell : handleSettingsHotkeys, SettingsCategorySpec, SettingsChromeActions, SettingsShell, SettingsShellState;
import dui.updates_diagnostics;
import dui.whats_new : toWhatsNewReleases, WhatsNewActions, WhatsNewCards;
import dui.window.backdrop : BackdropMaterial, BackdropSettings;
import dui.window.detachable : closeDetachedSettingsWindow, invalidateDetachedSettingsWindow, showDetachedSettingsWindow;
import dui.window.frame_chrome : applyWindowBackdrop;
import dui.window.whats_new_window : showWhatsNewWindow;

import gent_mail.config;
import gent_mail.dns_wizard;
import gent_mail.email_bridge;
import gent_mail.harnesses;
import gent_mail.model;
import gent_mail.report_html;
import gent_mail.server : tryStartBackgroundServer;
import gent_mail.store;
import gent_mail.typst_export : exportMessageToTypstPdf;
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
    about,
}

enum CenterMode : ubyte
{
    topics,
    stream,
}

enum ReaderMode : ubyte
{
    thread,
    report,
    compose,
    persona,
}

struct DropRect
{
    string id;
    float x, y, w, h;
}

struct GuiState
{
    GentMailConfig cfg;
    MailStore store;
    string dataDir;
    bool serverActive;

    Screen screen = Screen.inbox;
    SettingsTab settingsTab = SettingsTab.email;
    CenterMode centerMode = CenterMode.topics;
    ReaderMode readerMode = ReaderMode.thread;

    State!string searchText = State!string("");
    State!string replyDraft = State!string("");
    State!string newTopicTitleDraft = State!string("");
    State!bool spinOffTopic = State!bool(false);

    State!string composeSubj = State!string("");
    State!string composeBody = State!string("");
    State!string personaNameDraft = State!string("");
    State!string personaArchDraft = State!string("");
    State!string personaTagDraft = State!string("");
    State!string personaToneDraft = State!string("");
    State!string personaAccentDraft = State!string("#E0249A");

    State!bool activityExpanded = State!bool(false);
    State!bool boilerplateExpanded = State!bool(false);

    State!string domainDraft = State!string("");
    State!string destDraft = State!string("");
    State!string portDraft = State!string("47821");
    State!string zoneDraft = State!string("");
    State!bool emailMirror = State!bool(true);
    State!bool autoDeleteInvalidated = State!bool(true);
    State!bool showWhatsNewOnUpdate = State!bool(true);
    State!float leftWidth = State!float(248f);
    State!float rightWidth = State!float(480f);
    State!float centerSplitWidth = State!float(360f);
    State!bool leftCollapsed = State!bool(false);
    State!bool messageSearchOpen = State!bool(false);
    State!string messageSearchText = State!string("");
    State!string customHarnessId = State!string("");
    State!string customHarnessName = State!string("");
    State!string customHarnessLocalPart = State!string("");
    State!string customHarnessIcon = State!string("terminal");
    State!string customHarnessAccent = State!string("#E0249A");
    State!bool updAutoCheck = State!bool(true);
    State!bool updVerboseLogs = State!bool(false);
    State!int tick = State!int(0);

    bool messagePoppedOut;
    bool settingsDetached;
    bool accentEdgeTouching;
    bool topGlowEnabled = true;
    bool showWindowCaptionButtons = true;
    bool windowMaximized;
    void delegate() @trusted onWinMinimize;
    void delegate() @trusted onWinMaximize;
    void delegate() @trusted onWinClose;
    void delegate(string focusKey) @safe onFocusByKey;
    DuiApp* appPtr;

    string statusFilter = "";
    string harnessFilter;
    string convFilter;
    string selectedTopicId;
    string selectedId;
    string editPersonaConvId;
    string[] composeRefTopicIds;
    string mergeSourceTopicId;

    string draggingTopicId;
    string dropHoverTopicId;
    bool dropHoverComposeRef;
    DropRect[] topicDropRects;
    DropRect composeRefRect;

    string statusNotice = "Ready";
    string dnsResultText;

    SourceConversation[] conversations;
    TopicThread[] topics;
    MailMessage[] topicMessages;
    MailMessage[] messages;
    MailboxCounts counts;
    HarnessAddress[] harnesses;
    HarnessProfile[] harnessProfiles;
    WhatsNewRelease[] releases;

    bool isDark = true;
    bool pendingWhatsNew;
    void* hostHwnd;
    RenderPolicy renderPolicy;
    BackdropSettings backdropSettings;
    SettingsShellState settingsShell;
    AppEssentials essentials;
    DeepLinkController deepLink;
    ThemeSyncClient themeSync;
    void delegate() @trusted onHostInvalidate;
    void delegate() @trusted onHostWakePacer;
}

private const(IconGlyph)* lucideForKey(string key) @safe
{
    switch (key)
    {
    case "book-open": return lucideBookOpen();
    case "globe": return lucideGlobe();
    case "layers": return lucideLayers();
    case "layout-grid": return lucideLayoutGrid();
    case "wrench": return lucideWrench();
    case "file-text": return lucideFileText();
    case "activity": return lucideActivity();
    case "gauge": return lucideGauge();
    case "sticky-note": return lucideStickyNote();
    case "house": return lucideHouse();
    case "palette": return lucidePalette();
    case "refresh-cw": return lucideRefreshCw();
    case "bug": return lucideBug();
    case "shield": return lucideShield();
    case "search": return lucideSearch();
    case "code": return lucideCode();
    case "terminal": return lucideTerminal();
    case "cpu": return lucideCpu();
    case "folder": return lucideFolder();
    default: return lucideSparkles();
    }
}

private ColorRgba parseHexColor(string hex, ColorRgba fallback) @safe pure nothrow
{
    auto s = hex.strip;
    if (s.length && s[0] == '#')
        s = s[1 .. $];
    if (s.length != 6)
        return fallback;
    int hexDigit(char c) @safe pure nothrow
    {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'a' && c <= 'f') return c - 'a' + 10;
        if (c >= 'A' && c <= 'F') return c - 'A' + 10;
        return -1;
    }
    int r1 = hexDigit(s[0]), r2 = hexDigit(s[1]);
    int g1 = hexDigit(s[2]), g2 = hexDigit(s[3]);
    int b1 = hexDigit(s[4]), b2 = hexDigit(s[5]);
    if (r1 < 0 || r2 < 0 || g1 < 0 || g2 < 0 || b1 < 0 || b2 < 0)
        return fallback;
    return ColorRgba.rgb(cast(ubyte)(r1 * 16 + r2), cast(ubyte)(g1 * 16 + g2), cast(ubyte)(b1 * 16 + b2));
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
                const float lerpMs = appPtr.anims.reducedMotion ? 0f : sp.themeSync.lerpDurationMs;
                appPtr.theme.setTokens(nextTokens, dark ? ThemeMode.dark : ThemeMode.light, lerpMs);
                appPtr.dew.windowBackground = appPtr.theme.current.colors.windowBackground;
            }
            if (onThemeApplied !is null)
                onThemeApplied(dark);
            if (appPtr !is null)
                appPtr.requestRebuild();
            if (sp.onHostWakePacer !is null)
                sp.onHostWakePacer();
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

private void syncActiveSelection(ref GuiState st) @trusted
{
    if (st.store is null)
        return;
    st.store.setActiveSelection(st.convFilter.length ? st.convFilter : "",
        st.selectedTopicId, st.selectedId);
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
    st.leftWidth = clamp(max(st.cfg.leftPaneWidth, 248f), 210f, 340f);
    st.rightWidth = clamp(max(st.cfg.centerPaneWidth, 480f), 360f, 700f);
    st.centerSplitWidth = clamp(st.cfg.centerPaneWidth, 300f, 520f);
    st.isDark = st.cfg.isDark;
}

private void refreshInbox(ref GuiState st) @trusted
{
    if (st.store is null)
        return;
    st.harnessProfiles = loadAllHarnessProfiles();
    HarnessAddress[] profileAddrs;
    profileAddrs.reserve(st.harnessProfiles.length);
    foreach (ref hp; st.harnessProfiles)
        profileAddrs ~= hp.toAddress(st.cfg.domain);
    if (profileAddrs.length)
        st.store.seedHarnesses(profileAddrs);
    st.counts = st.store.counts();
    st.harnesses = st.store.listHarnesses();
    st.conversations = st.store.listSourceConversations();
    st.topics = st.store.listTopics(st.convFilter, st.statusFilter, st.harnessFilter, st.searchText.value);

    MailFilter f;
    f.status = st.statusFilter;
    f.harness = st.harnessFilter;
    f.sourceConversationId = st.convFilter;
    f.search = st.searchText.value;
    f.limit = 80;
    st.messages = st.store.listMessages(f);

    if (st.topics.length)
    {
        bool found;
        foreach (ref t; st.topics)
            if (t.id == st.selectedTopicId) { found = true; break; }
        if (!found)
            st.selectedTopicId = st.topics[0].id;
        st.topicMessages = st.store.listTopicMessages(st.selectedTopicId);
        if (st.topicMessages.length)
            st.selectedId = st.topicMessages[$ - 1].id;
    }
    else
    {
        st.selectedTopicId = "";
        st.topicMessages = null;
        if (st.messages.length)
            st.selectedId = st.messages[0].id;
        else
            st.selectedId = "";
    }
    syncActiveSelection(st);
}

private MailMessage* selectedMessage(ref GuiState st) @trusted
{
    foreach (ref m; st.topicMessages)
        if (m.id == st.selectedId)
            return &m;
    if (st.topicMessages.length)
        return &st.topicMessages[$ - 1];
    foreach (ref m; st.messages)
        if (m.id == st.selectedId)
            return &m;
    return null;
}

private SourceConversation* findConversation(ref GuiState st, string id) @trusted
{
    foreach (ref sc; st.conversations)
        if (sc.id == id)
            return &sc;
    return null;
}

private TopicThread* findTopic(ref GuiState st, string id) @trusted
{
    foreach (ref t; st.topics)
        if (t.id == id)
            return &t;
    return null;
}

// ── D `foreach` closure factory helpers ───────────────────────────────────────

private ClickHandler makeHarnessNavClick(GuiState* sp, string hid) @trusted
{
    return () @trusted {
        sp.screen = Screen.inbox;
        sp.harnessFilter = sp.harnessFilter == hid ? "" : hid;
        sp.statusFilter = "";
        sp.convFilter = "";
        sp.readerMode = ReaderMode.thread;
        refreshInbox(*sp);
        sp.tick = sp.tick.value + 1;
    };
}

private ClickHandler makeConvNavClick(GuiState* sp, string cid) @trusted
{
    return () @trusted {
        sp.screen = Screen.inbox;
        sp.convFilter = sp.convFilter == cid ? "" : cid;
        sp.statusFilter = "";
        sp.harnessFilter = "";
        sp.readerMode = ReaderMode.thread;
        refreshInbox(*sp);
        sp.tick = sp.tick.value + 1;
    };
}

private ClickHandler makeEditPersonaClick(GuiState* sp, string cid) @trusted
{
    return () @trusted {
        SourceConversation sc;
        if (!sp.store.getSourceConversation(cid, sc))
            return;
        sp.screen = Screen.inbox;
        sp.editPersonaConvId = cid;
        sp.personaNameDraft = sc.personaName;
        sp.personaArchDraft = sc.personaArchetype;
        sp.personaTagDraft = sc.personaTagline;
        sp.personaToneDraft = sc.personaTonePrompt;
        sp.personaAccentDraft = sc.personaAccent;
        sp.readerMode = ReaderMode.persona;
        sp.tick = sp.tick.value + 1;
    };
}

private ClickHandler makeTopicCardClick(GuiState* sp, string tid) @trusted
{
    return () @trusted {
        sp.selectedTopicId = tid;
        sp.readerMode = ReaderMode.thread;
        sp.topicMessages = sp.store.listTopicMessages(tid);
        if (sp.topicMessages.length)
            sp.selectedId = sp.topicMessages[$ - 1].id;
        syncActiveSelection(*sp);
        sp.tick = sp.tick.value + 1;
    };
}

private ClickHandler makeMergeButtonClick(GuiState* sp, string tid) @trusted
{
    return () @trusted {
        if (!sp.mergeSourceTopicId.length)
        {
            sp.mergeSourceTopicId = tid;
            sp.statusNotice = "Pick another topic card's 'Drop here' button to merge.";
        }
        else if (sp.mergeSourceTopicId == tid)
        {
            sp.mergeSourceTopicId = "";
            sp.statusNotice = "Merge cancelled.";
        }
        else
        {
            if (sp.store.mergeTopics(sp.mergeSourceTopicId, tid))
                sp.statusNotice = "Merged topic into thread.";
            sp.mergeSourceTopicId = "";
            sp.selectedTopicId = tid;
            refreshInbox(*sp);
        }
        sp.tick = sp.tick.value + 1;
    };
}

private ClickHandler makeAddRefClick(GuiState* sp, string tid) @trusted
{
    return () @trusted {
        if (!sp.composeRefTopicIds.canFind(tid))
            sp.composeRefTopicIds ~= tid;
        sp.readerMode = ReaderMode.compose;
        sp.statusNotice = "Added topic reference to composer.";
        sp.tick = sp.tick.value + 1;
    };
}

private ClickHandler makeRemoveRefClick(GuiState* sp, string tid) @trusted
{
    return () @trusted {
        string[] kept;
        foreach (r; sp.composeRefTopicIds)
            if (r != tid) kept ~= r;
        sp.composeRefTopicIds = kept;
        sp.tick = sp.tick.value + 1;
    };
}

private ClickHandler makeMessageCardClick(GuiState* sp, string mid, string tid) @trusted
{
    return () @trusted {
        sp.selectedId = mid;
        if (tid.length) sp.selectedTopicId = tid;
        sp.readerMode = ReaderMode.thread;
        syncActiveSelection(*sp);
        sp.tick = sp.tick.value + 1;
    };
}

private void recordTopicDropRect(GuiState* sp, string tid, float x, float y, float w, float h) @trusted
{
    foreach (ref r; sp.topicDropRects)
    {
        if (r.id == tid)
        {
            r.x = x; r.y = y; r.w = w; r.h = h;
            return;
        }
    }
    sp.topicDropRects ~= DropRect(tid, x, y, w, h);
}

private GestureHandler makeTopicDragHandler(GuiState* sp, string tid) @trusted
{
    return (GestureEvent g) @safe {
        () @trusted {
            if (g.kind == GestureKind.Tap && g.ended)
            {
                sp.selectedTopicId = tid;
                sp.readerMode = ReaderMode.thread;
                sp.topicMessages = sp.store.listTopicMessages(tid);
                if (sp.topicMessages.length)
                    sp.selectedId = sp.topicMessages[$ - 1].id;
                syncActiveSelection(*sp);
                sp.tick = sp.tick.value + 1;
                return;
            }
            if (g.kind == GestureKind.Drag && !g.ended)
            {
                sp.draggingTopicId = tid;
                sp.dropHoverTopicId = "";
                sp.dropHoverComposeRef = false;
                if (sp.readerMode == ReaderMode.compose &&
                    g.x >= sp.composeRefRect.x && g.x <= sp.composeRefRect.x + sp.composeRefRect.w &&
                    g.y >= sp.composeRefRect.y && g.y <= sp.composeRefRect.y + sp.composeRefRect.h)
                {
                    sp.dropHoverComposeRef = true;
                }
                else
                {
                    foreach (ref dr; sp.topicDropRects)
                    {
                        if (dr.id != tid && g.x >= dr.x && g.x <= dr.x + dr.w && g.y >= dr.y && g.y <= dr.y + dr.h)
                        {
                            sp.dropHoverTopicId = dr.id;
                            break;
                        }
                    }
                }
                return;
            }
            if (g.ended && sp.draggingTopicId == tid)
            {
                if (sp.dropHoverComposeRef)
                {
                    if (!sp.composeRefTopicIds.canFind(tid))
                        sp.composeRefTopicIds ~= tid;
                    sp.statusNotice = "Referenced topic in composer.";
                }
                else if (sp.dropHoverTopicId.length && sp.dropHoverTopicId != tid)
                {
                    if (sp.store.mergeTopics(tid, sp.dropHoverTopicId))
                    {
                        sp.selectedTopicId = sp.dropHoverTopicId;
                        sp.statusNotice = "Merged topics via drag-and-drop.";
                        refreshInbox(*sp);
                    }
                }
                sp.draggingTopicId = "";
                sp.dropHoverTopicId = "";
                sp.dropHoverComposeRef = false;
                sp.tick = sp.tick.value + 1;
            }
        }();
    };
}

private Widget navItem(string label, int count, bool active, void delegate() @safe onClick,
    const(IconGlyph)* icon = null, string focusKeyStr = null) @trusted
{
    return NavRow(icon, label, active, onClick, focusKeyStr, null, count > 0 ? count.to!string : null);
}

private Widget renderFileChipWidget(const ref FileChip c) @trusted
{
    string badgeGlyph = "▪";
    auto badgeVar = BadgeVariant.secondary;
    switch (c.kind)
    {
    case "md": badgeGlyph = "M↓"; badgeVar = BadgeVariant.accent; break;
    case "json": badgeGlyph = "{}"; badgeVar = BadgeVariant.outline; break;
    case "code": badgeGlyph = "<>"; badgeVar = BadgeVariant.secondary; break;
    case "config": badgeGlyph = "cfg"; badgeVar = BadgeVariant.outline; break;
    default: break;
    }
    Widget[] kids = [
        Badge(badgeGlyph, badgeVar),
        Label(c.label.length ? c.label : c.path, LabelStyle.caption),
    ];
    if (c.added > 0)
        kids ~= Badge("+" ~ c.added.to!string, BadgeVariant.secondary);
    if (c.removed > 0)
        kids ~= Badge("-" ~ c.removed.to!string, BadgeVariant.outline);
    return hintSurface(
        HStack(kids).spacing(4).paddingXY(6, 3).alignItems(AlignItems.Center),
        SurfaceRole.card, true, 6);
}

private string truncatePreview(string text, size_t maxChars = 120) @safe
{
    import std.utf : stride;
    if (!text.length) return "";
    char[] flat;
    flat.reserve(min(text.length, maxChars + 8));
    bool prevSpace = false;
    size_t i = 0, chars = 0;
    while (i < text.length)
    {
        const ch = text[i];
        if (ch == '\r' || ch == '\n' || ch == '\t' || ch == ' ')
        {
            if (!prevSpace && flat.length) { flat ~= ' '; chars++; prevSpace = true; }
            i++; continue;
        }
        prevSpace = false;
        const step = stride(text, i);
        const end = min(i + step, text.length);
        flat ~= text[i .. end];
        i = end; chars++;
        if (chars >= maxChars) { if (i < text.length) flat ~= "…"; break; }
    }
    return flat.idup.strip;
}

private Widget buildTopBar(ref GuiState st) @trusted
{
    auto sp = &st;
    Widget emblem = VectorIcon(lucideLayers(), st.screen == Screen.settings ? 18 : 20);
    if (st.screen == Screen.settings)
    {
        Widget[] sRow = [
            Container().width(12).height(1),
            emblem,
            Label(appName, LabelStyle.headline).margin(0),
            Spacer().windowDragRegion(true),
        ];
        if (st.showWindowCaptionButtons)
        {
            sRow ~= WindowCaptionButtons(st.windowMaximized,
                st.onWinMinimize, st.onWinMaximize, st.onWinClose, 46f, 32f);
        }
        return hintSurface(
            HStack(sRow)
                .spacing(6)
                .paddingXY(0, 0)
                .height(34f)
                .width(Length.percent(100))
                .alignItems(AlignItems.Center)
                .windowDragRegion(true),
            SurfaceRole.titleBar, false);
    }

    Widget newBtn = StyledButton("+ New Email", ButtonVariant.accent, () @safe {
        sp.screen = Screen.inbox;
        sp.readerMode = ReaderMode.compose;
        sp.tick = sp.tick.value + 1;
    }).height(30).margin(0);

    Widget centerSlot = SearchField(st.searchText, "Search topics...", () @safe {
        refreshInbox(*sp);
        sp.tick = sp.tick.value + 1;
    }, 14f, "Ctrl+F", "gent:global-search").width(340).height(30);

    Widget[] row = [
        Container().width(12).height(1),
        emblem,
        newBtn,
        Spacer().windowDragRegion(true),
        centerSlot,
        Spacer().windowDragRegion(true),
    ];
    if (st.showWindowCaptionButtons)
    {
        row ~= WindowCaptionButtons(st.windowMaximized,
            st.onWinMinimize, st.onWinMaximize, st.onWinClose, 46f, 32f);
    }

    return hintSurface(
        HStack(row)
            .spacing(8)
            .paddingXY(0, 0)
            .height(46f)
            .width(Length.percent(100))
            .alignItems(AlignItems.Center)
            .windowDragRegion(true),
        SurfaceRole.titleBar, false);
}

private SidebarEntry[] buildSidebarEntries(ref GuiState st) @trusted
{
    auto sp = &st;
    SidebarEntry[] entries;
    entries ~= SidebarEntry.item(SidebarActionItem(
        "followups", lucideSparkles(), "Follow-ups",
        st.counts.needsFollowup > 0 ? st.counts.needsFollowup.to!string : null,
        st.statusFilter == MessageStatus.needsFollowup && !st.convFilter.length && !st.harnessFilter.length,
        () @safe {
            sp.screen = Screen.inbox; sp.statusFilter = MessageStatus.needsFollowup;
            sp.harnessFilter = ""; sp.convFilter = "";
            refreshInbox(*sp); sp.tick = sp.tick.value + 1;
        }, "nav:followups"));
    entries ~= SidebarEntry.item(SidebarActionItem(
        "all", lucideLayoutGrid(), "All topics",
        st.counts.topicCount > 0 ? st.counts.topicCount.to!string : null,
        !st.statusFilter.length && !st.harnessFilter.length && !st.convFilter.length,
        () @safe {
            sp.screen = Screen.inbox; sp.statusFilter = "";
            sp.harnessFilter = ""; sp.convFilter = "";
            refreshInbox(*sp); sp.tick = sp.tick.value + 1;
        }, "nav:all"));
    entries ~= SidebarEntry.item(SidebarActionItem(
        "replied", lucideCheck(), "Replied",
        st.counts.replied > 0 ? st.counts.replied.to!string : null,
        st.statusFilter == MessageStatus.replied,
        () @safe {
            sp.screen = Screen.inbox; sp.statusFilter = MessageStatus.replied;
            sp.harnessFilter = ""; sp.convFilter = "";
            refreshInbox(*sp); sp.tick = sp.tick.value + 1;
        }, "nav:replied"));
    entries ~= SidebarEntry.item(SidebarActionItem(
        "invalidated", lucideX(), "Invalidated",
        st.counts.invalidated > 0 ? st.counts.invalidated.to!string : null,
        st.statusFilter == MessageStatus.invalidated,
        () @safe {
            sp.screen = Screen.inbox; sp.statusFilter = MessageStatus.invalidated;
            sp.harnessFilter = ""; sp.convFilter = "";
            refreshInbox(*sp); sp.tick = sp.tick.value + 1;
        }, "nav:invalidated"));

    entries ~= SidebarEntry.separator();

    SidebarActionItem[] convItems;
    foreach (ref sc; st.conversations)
    {
        auto cid = sc.id;
        auto iconKey = inferProjectIconKey(sc.title, sc.personaIcon);
        convItems ~= SidebarActionItem(
            "conv:" ~ cid,
            lucideForKey(iconKey),
            sc.personaName.length ? sc.personaName : sc.title,
            sc.topicCount > 0 ? sc.topicCount.to!string : null,
            st.convFilter == cid,
            makeConvNavClick(sp, cid),
            "nav:conv:" ~ cid);
    }
    Widget convFooter = st.convFilter.length
        ? HStack(
            StyledButton("Customize persona", ButtonVariant.bordered, makeEditPersonaClick(sp, st.convFilter))
                .flexGrow(1)
        ).paddingXY(4, 2).width(Length.percent(100))
        : Widget.init;
    entries ~= SidebarEntry.group(SidebarGroup(
        "conversations", "Source Conversations", lucideBookOpen(), convItems, convFooter, "None yet"));

    entries ~= SidebarEntry.separator();

    SidebarActionItem[] harnessItems;
    foreach (ref h; st.harnesses)
    {
        auto cnt = st.counts.byHarness.get(h.id, 0);
        auto prof = findHarnessProfile(st.harnessProfiles, h.id);
        harnessItems ~= SidebarActionItem(
            "harness:" ~ h.id,
            lucideForKey(prof.icon),
            h.displayName,
            cnt > 0 ? cnt.to!string : null,
            st.harnessFilter == h.id,
            makeHarnessNavClick(sp, h.id),
            "nav:harness:" ~ h.id);
    }
    entries ~= SidebarEntry.group(SidebarGroup(
        "harnesses", "Harnesses", lucideCpu(), harnessItems, Widget.init, "No harnesses"));
    return entries;
}

private Widget buildLeftPane(ref GuiState st) @trusted
{
    auto sp = &st;
    auto entries = buildSidebarEntries(st);

    if (st.appPtr !is null)
    {
        auto ap = st.appPtr;
        ap.buildHoverFlyout = (ref UiBuilder ui, float, float) @trusted {
            const fid = ap.hoverFlyouts.activeId;
            if (fid == "item:__settings__")
            {
                return HStack(Label("Settings", LabelStyle.body).margin(0))
                    .paddingXY(10, 6).height(Length.percent(100)).alignItems(AlignItems.Center);
            }
            return buildSidebarHoverFlyout(entries, fid, () @safe {
                ap.hoverFlyouts.dismissImmediate();
            });
        };
    }

    auto footer = DevCentrSidebarFooter(() @safe {
        sp.screen = Screen.settings;
        if (sp.settingsTab == SettingsTab.whatsNew)
            sp.settingsTab = SettingsTab.appearance;
        sp.tick = sp.tick.value + 1;
    }, st.screen == Screen.settings, "nav:settings", st.leftCollapsed.value);

    Widget[] hdr = st.leftCollapsed.value
        ? null
        : [Label("Mailboxes", LabelStyle.caption).margin(0)];

    return CollapsibleSidebar(
        entries,
        st.leftCollapsed.value,
        () @safe {
            sp.leftCollapsed = !sp.leftCollapsed.value;
            sp.tick = sp.tick.value + 1;
        },
        st.leftWidth.value,
        56f,
        hdr,
        [footer],
        "scroll:left-nav");
}

private Widget buildCenterPane(ref GuiState st) @trusted
{
    auto sp = &st;
    st.topicDropRects.length = 0;

    auto header = HStack(
        StyledButton("Topics", st.centerMode == CenterMode.topics ? ButtonVariant.secondary : ButtonVariant.plain, () @safe {
            st.centerMode = CenterMode.topics; st.tick = st.tick.value + 1;
        }),
        StyledButton("Stream", st.centerMode == CenterMode.stream ? ButtonVariant.secondary : ButtonVariant.plain, () @safe {
            st.centerMode = CenterMode.stream; st.tick = st.tick.value + 1;
        }),
        Spacer(),
        Badge(st.topics.length.to!string ~ " topic(s)", BadgeVariant.secondary)
    ).spacing(6).paddingXY(8, 6).width(Length.percent(100)).alignItems(AlignItems.Center);

    Widget filterBanner;
    if (st.convFilter.length || st.harnessFilter.length || st.statusFilter.length)
    {
        string filterLabel;
        if (st.convFilter.length)
        {
            auto psc = findConversation(st, st.convFilter);
            filterLabel = "Source: " ~ (psc !is null && psc.personaName.length ? psc.personaName : st.convFilter);
        }
        else if (st.harnessFilter.length)
        {
            auto prof = findHarnessProfile(st.harnessProfiles, st.harnessFilter);
            filterLabel = "Harness: " ~ prof.displayName;
        }
        else
        {
            filterLabel = "Status: " ~ st.statusFilter;
        }
        filterBanner = hintSurface(
            HStack(
                Badge(filterLabel, BadgeVariant.accent),
                Spacer(),
                StyledButton("Clear", ButtonVariant.plain, () @safe {
                    sp.convFilter = "";
                    sp.harnessFilter = "";
                    sp.statusFilter = "";
                    refreshInbox(*sp);
                    sp.tick = sp.tick.value + 1;
                }).height(24).margin(0)
            ).spacing(6).paddingXY(10, 4).width(Length.percent(100)).alignItems(AlignItems.Center),
            SurfaceRole.muted, false, 6f);
    }

    EdgeAccentStyle selAccent;
    selAccent.edge = AccentEdge.left;
    selAccent.edgeInset = st.accentEdgeTouching ? 0f : 5f;
    selAccent.thickness = 3.5f;
    selAccent.contentGap = 12f;

    EdgeAccentStyle noAccent;
    noAccent.edge = AccentEdge.none;

    Widget[] cards;
    if (st.centerMode == CenterMode.topics)
    {
        if (!st.topics.length)
        {
            cards ~= Card([
                Label("No topic cards", LabelStyle.headline),
                Label("Send a message or click + New Email to start a topic thread.", LabelStyle.secondary)
                    .wrap(true).width(Length.percent(100))
            ]);
        }
        else
        {
            foreach (ref t; st.topics)
            {
                auto tid = t.id;
                bool sel = (tid == st.selectedTopicId && st.readerMode != ReaderMode.compose);
                bool dropHover = (sp.dropHoverTopicId == tid);
                auto hProf = findHarnessProfile(st.harnessProfiles, t.harness);
                auto iconBadge = hintSurface(
                    Container(Icon(lucideForKey(t.fallbackIcon), 16).width(16).height(16))
                        .padding(8).alignItems(AlignItems.Center),
                    SurfaceRole.card, true, 8);
                // Mail-piece card: Title FIRST, randomized icon underneath when no artwork image exists.
                Widget[] cardKids = [
                    HStack(
                        VectorIcon(lucideForKey(hProf.icon), 13),
                        Badge(hProf.displayName, BadgeVariant.secondary),
                        Spacer(),
                        Badge(t.messageCount.to!string ~ " msg", BadgeVariant.outline)
                    ).spacing(4).width(Length.percent(100)).alignItems(AlignItems.Center),
                    Label(t.title.length ? t.title : "Untitled topic", LabelStyle.headline)
                        .wrap(true).width(Length.percent(100)),
                    HStack(iconBadge,
                        Label(truncatePreview(t.previewSummary.length ? t.previewSummary : "No summary yet", 100), LabelStyle.secondary)
                            .wrap(true).flexGrow(1).minWidth(0)
                    ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center),
                    ButtonWrap([
                        StyledButton(sp.mergeSourceTopicId == tid ? "Cancel"
                            : (sp.mergeSourceTopicId.length ? "Drop here" : "Merge"),
                            ButtonVariant.bordered, makeMergeButtonClick(sp, tid)),
                        StyledButton("+ Ref", ButtonVariant.plain, makeAddRefClick(sp, tid))
                    ], null, 0f, 4f)
                ];
                auto card = EdgeAccentCard(
                    (sel || dropHover) ? selAccent : noAccent,
                    (sel || dropHover) ? SurfaceRole.listRowSelected : SurfaceRole.listRow,
                    sel || dropHover,
                    9f, 10f, 5f,
                    cardKids)
                    .focusable().cursor(CursorShape.Pointer)
                    .onClick(makeTopicCardClick(sp, tid));
                onGesture(card, makeTopicDragHandler(sp, tid));
                card = hintPostPaint(card, (ref DisplayList list, const ref ThemeTokens tokens,
                    float x, float y, float w, float h) @trusted {
                    recordTopicDropRect(sp, tid, x, y, w, h);
                });
                cards ~= card;
            }
        }
    }
    else
    {
        if (!st.messages.length)
            cards ~= Card([Label("Inbox clear", LabelStyle.headline)]);
        else
        {
            foreach (ref m; st.messages)
            {
                auto mid = m.id;
                auto tid = m.topicId;
                bool sel = (mid == st.selectedId);
                auto hProf = findHarnessProfile(st.harnessProfiles, m.harness);
                auto box = EdgeAccentCard(
                    sel ? selAccent : noAccent,
                    sel ? SurfaceRole.listRowSelected : SurfaceRole.listRow,
                    sel,
                    8f, 10f, 3f,
                    HStack(
                        VectorIcon(lucideForKey(hProf.icon), 13),
                        Badge(hProf.displayName, BadgeVariant.secondary),
                        Spacer(),
                        Badge(m.status, BadgeVariant.outline)
                    ).spacing(6).width(Length.percent(100)).alignItems(AlignItems.Center),
                    Label(m.subject.length ? m.subject : "Follow-up", LabelStyle.headline).wrap(true).width(Length.percent(100)),
                    Label(truncatePreview(m.summary.length ? m.summary : m.bodyText, 120), LabelStyle.secondary)
                        .wrap(true).width(Length.percent(100)))
                 .focusable().cursor(CursorShape.Pointer)
                 .onClick(makeMessageCardClick(sp, mid, tid));
                cards ~= box;
            }
        }
    }

    auto scroll = ScrollArea_("msg-list", LongCol(cards, 6f).padding(8));
    Widget[] topKids = [header];
    if (filterBanner.id.valid)
        topKids ~= HStack(filterBanner).paddingXY(8, 2).width(Length.percent(100));
    topKids ~= Separator(false);
    topKids ~= scroll;
    return VStack(topKids)
        .width(Length.percent(100)).height(Length.percent(100)).minWidth(300f).alignItems(AlignItems.Stretch);
}

private Widget buildComposePane(ref GuiState st) @trusted
{
    auto sp = &st;
    Widget[] refChips;
    foreach (tid; st.composeRefTopicIds)
    {
        auto pt = findTopic(st, tid);
        auto title = pt !is null ? pt.title : tid;
        refChips ~= hintSurface(
            HStack(
                Label(title, LabelStyle.caption),
                StyledButton("×", ButtonVariant.plain, makeRemoveRefClick(sp, tid)).margin(0)
            ).spacing(4).paddingXY(6, 2).alignItems(AlignItems.Center),
            SurfaceRole.card, true, 999);
    }
    Widget refBar = VStack(
        Label("Referenced Topics (drag cards here or click + Ref)", LabelStyle.caption)
            .wrap(true).width(Length.percent(100)),
        refChips.length ? ButtonWrap(refChips, null, 0f, 6f)
            : Label("Drop existing topic cards here to compose across them.", LabelStyle.secondary)
                .wrap(true).width(Length.percent(100))
    ).padding(10).spacing(6).width(Length.percent(100)).alignItems(AlignItems.Stretch);
    refBar = hintPostPaint(refBar, (ref DisplayList list, const ref ThemeTokens tokens,
        float x, float y, float w, float h) @trusted {
        sp.composeRefRect = DropRect("compose-ref", x, y, w, h);
    });
    auto dropSurface = hintSurface(refBar,
        st.dropHoverComposeRef ? SurfaceRole.listRowSelected : SurfaceRole.card, true, 8);

    return ScrollArea_("compose-scroll",
        VStack(
            Card([
                SectionHeader("New Email"),
                dropSurface,
                Label("Subject / New Topic Title", LabelStyle.headline),
                boundTextField(st.composeSubj, "e.g., Coordinate channel rollout").width(Length.percent(100)),
                Label("Message Body", LabelStyle.headline),
                boundTextField(st.composeBody, "Write your email...").width(Length.percent(100)),
                ButtonWrap([
                    StyledButton("Send new topic", ButtonVariant.accent, () @safe {
                        auto subj = st.composeSubj.value.strip;
                        if (!subj.length) return;
                        MailMessage m;
                        m.senderRole = "user";
                        m.harness = st.harnessFilter.length ? st.harnessFilter : "agy";
                        m.sourceConversationId = st.convFilter.length ? st.convFilter : "conv-general";
                        m.conversationId = m.sourceConversationId;
                        m.subject = subj;
                        m.bodyText = st.composeBody.value.strip;
                        m.bodyMarkdown = m.bodyText;
                        m.summary = truncatePreview(m.bodyText, 120);
                        m.fromAddr = st.cfg.destinationEmail.length ? st.cfg.destinationEmail : ("user@" ~ st.cfg.domain);
                        m.toAddr = addressForHarness(st.cfg, m.harness);
                        m.referencedTopicIds = st.composeRefTopicIds.dup;
                        m.status = MessageStatus.open;
                        st.store.insertMessage(m, subj);
                        st.composeSubj = "";
                        st.composeBody = "";
                        st.composeRefTopicIds.length = 0;
                        st.readerMode = ReaderMode.thread;
                        st.statusNotice = "Created new topic thread.";
                        refreshInbox(st);
                        st.tick = st.tick.value + 1;
                    }),
                    StyledButton("Cancel", ButtonVariant.bordered, () @safe {
                        st.readerMode = ReaderMode.thread;
                        st.tick = st.tick.value + 1;
                    })
                ], null, 0f, 8f)
            ])
        ).padding(14).width(Length.percent(100)).alignItems(AlignItems.Stretch)
    );
}

private Widget buildPersonaEditorPane(ref GuiState st) @trusted
{
    auto sp = &st;
    return ScrollArea_("persona-scroll",
        VStack(
            Card([
                SectionHeader("Customize Character Persona"),
                Label("Each source conversation bucket keeps a distinct character persona so related topic cards feel cohesive.", LabelStyle.secondary)
                    .wrap(true).width(Length.percent(100)),
                Label("Name", LabelStyle.headline),
                boundTextField(st.personaNameDraft, "Archivist Mira").width(Length.percent(100)),
                Label("Archetype", LabelStyle.headline),
                boundTextField(st.personaArchDraft, "Keeper of Context").width(Length.percent(100)),
                Label("Tagline", LabelStyle.headline),
                boundTextField(st.personaTagDraft, "Quietly links threads...").width(Length.percent(100)),
                Label("Tone Prompt", LabelStyle.headline),
                boundTextField(st.personaToneDraft, "Warm, concise...").width(Length.percent(100)),
                ButtonWrap([
                    StyledButton("Save persona", ButtonVariant.accent, () @safe {
                        if (sp.editPersonaConvId.length)
                            sp.store.updatePersona(sp.editPersonaConvId,
                                sp.personaNameDraft.value, sp.personaArchDraft.value,
                                "sparkles", sp.personaAccentDraft.value,
                                sp.personaTagDraft.value, sp.personaToneDraft.value);
                        sp.readerMode = ReaderMode.thread;
                        sp.statusNotice = "Persona saved.";
                        refreshInbox(*sp);
                        sp.tick = sp.tick.value + 1;
                    }),
                    StyledButton("Randomize", ButtonVariant.secondary, () @safe {
                        if (sp.editPersonaConvId.length)
                        {
                            auto p = sp.store.randomizePersona(sp.editPersonaConvId);
                            sp.personaNameDraft = p.personaName;
                            sp.personaArchDraft = p.personaArchetype;
                            sp.personaTagDraft = p.personaTagline;
                            sp.personaToneDraft = p.personaTonePrompt;
                            sp.personaAccentDraft = p.personaAccent;
                            refreshInbox(*sp);
                        }
                        sp.tick = sp.tick.value + 1;
                    }),
                    StyledButton("Back", ButtonVariant.bordered, () @safe {
                        sp.readerMode = ReaderMode.thread;
                        sp.tick = sp.tick.value + 1;
                    })
                ], null, 0f, 8f)
            ])
        ).padding(14).width(Length.percent(100)).alignItems(AlignItems.Stretch)
    );
}

private Widget buildReaderPane(ref GuiState st) @trusted
{
    if (st.readerMode == ReaderMode.compose)
        return buildComposePane(st);
    if (st.readerMode == ReaderMode.persona)
        return buildPersonaEditorPane(st);

    auto pm = selectedMessage(st);
    if (pm is null)
    {
        return VStack(
            Card([
                Label("Select a topic card", LabelStyle.title3).wrap(true).width(Length.percent(100)),
                Label("Pick a mail-piece topic card in the middle pane, drag one card onto another to merge split topics, or click + New Email to compose across referenced topics.", LabelStyle.secondary)
                    .wrap(true).width(Length.percent(100)),
                ButtonWrap([
                    StyledButton("Locked Report Viewer", ButtonVariant.secondary, () @trusted {
                        try { browse("http://" ~ st.cfg.listenHost ~ ":" ~ st.cfg.listenPort.to!string ~ "/viewer/live"); } catch (Exception) {}
                    }),
                    StyledButton("Refresh", ButtonVariant.bordered, () @safe {
                        refreshInbox(st); st.tick = st.tick.value + 1;
                    })
                ], null, 0f, 8f)
            ])
        ).padding(16).width(Length.percent(100)).alignItems(AlignItems.Stretch);
    }

    auto m = *pm;
    auto sp = &st;
    auto psc = findConversation(st, m.sourceConversationId);
    auto ptopic = findTopic(st, m.topicId);

    // 1. Top Component Zone: Persona, Topic, Referenced Topics, Antigravity File/Diff Chips, Quick Actions
    Widget[] actionBtns;
    if (m.deeplink.length)
        actionBtns ~= StyledButton("Chat", ButtonVariant.accent, () @trusted {
            try { browse(m.deeplink); } catch (Exception) {}
        });
    actionBtns ~= StyledButton("Locked Report", ButtonVariant.secondary, () @trusted {
        syncActiveSelection(*sp);
        try { browse("http://" ~ sp.cfg.listenHost ~ ":" ~ sp.cfg.listenPort.to!string ~ "/viewer/live"); } catch (Exception) {}
    });
    if (m.sourceConversationId.length)
        actionBtns ~= StyledButton("Persona", ButtonVariant.bordered, makeEditPersonaClick(sp, m.sourceConversationId));
    actionBtns ~= StyledButton("Typst PDF", ButtonVariant.bordered, () @trusted {
        TopicThread tt; if (ptopic !is null) tt = *ptopic;
        SourceConversation sc; if (psc !is null) sc = *psc;
        auto res = exportMessageToTypstPdf(sp.dataDir, m, tt, sc);
        if (res.ok)
        {
            sp.store.updateTypstPdfPath(m.id, res.pdfPath);
            sp.statusNotice = "Exported PDF.";
            try { browse(res.pdfPath); } catch (Exception) {}
        }
        else
            sp.statusNotice = "Typst export note saved.";
        sp.tick = sp.tick.value + 1;
    });
    if (m.status != MessageStatus.invalidated)
        actionBtns ~= StyledButton("Clear", ButtonVariant.bordered, () @safe {
            auto affected = st.store.invalidateConversation(m.conversationId.length ? m.conversationId : m.sourceConversationId,
                "Invalidated in desktop GUI");
            foreach (ref a; affected)
                trashMirroredEmail(st.cfg, a, true);
            st.statusNotice = "Invalidated " ~ affected.length.to!string ~ " msg.";
            refreshInbox(st);
            st.tick = st.tick.value + 1;
        });

    Widget[] headerKids = [
        HStack(
            Badge(psc !is null && psc.personaName.length ? psc.personaName : harnessDisplayName(m.harness), BadgeVariant.accent),
            Badge(m.status, BadgeVariant.outline),
            Spacer(),
            Label(st.statusNotice, LabelStyle.caption)
        ).spacing(6).width(Length.percent(100)).alignItems(AlignItems.Center),
        Label(m.subject.length ? m.subject : "Follow-up", LabelStyle.title3).wrap(true).width(Length.percent(100)),
        Label("From: " ~ m.fromAddr ~ "  •  Topic: " ~ (ptopic !is null ? ptopic.title : m.topicId), LabelStyle.caption)
            .wrap(true).width(Length.percent(100)),
    ];
    if (m.fileChips.length)
    {
        Widget[] chipWidgets;
        foreach (ref fc; m.fileChips)
            chipWidgets ~= renderFileChipWidget(fc);
        headerKids ~= ButtonWrap(chipWidgets, null, 0f, 6f);
    }
    if (m.referencedTopicIds.length)
    {
        Widget[] refBadges;
        foreach (rid; m.referencedTopicIds)
            refBadges ~= Badge("Ref: " ~ rid, BadgeVariant.outline);
        headerKids ~= ButtonWrap(refBadges, null, 0f, 4f);
    }
    headerKids ~= ButtonWrap(actionBtns, null, 0f, 6f);
    auto headerCard = Card(headerKids);

    // 2. Main Email Surface (Layer 2)
    Widget[] bodyKids;
    if (m.greeting.length)
        bodyKids ~= Label(m.greeting, LabelStyle.body).wrap(true).width(Length.percent(100));
    auto mainProse = m.bodyMarkdown.length ? m.bodyMarkdown : (m.bodyText.length ? m.bodyText : m.summary);
    if (mainProse.length)
        bodyKids ~= Label(mainProse, LabelStyle.body).wrap(true).width(Length.percent(100));
    foreach (note; m.initiativeNotes)
        bodyKids ~= Alert("Initiative note", note, AlertVariant.info);
    if (m.signature.length)
        bodyKids ~= Label(m.signature, LabelStyle.secondary).wrap(true).width(Length.percent(100));
    if (m.replyText.length)
        bodyKids ~= Alert("Your reply", m.replyText, AlertVariant.info);
    if (m.invalidatedReason.length)
        bodyKids ~= Alert("Invalidated", m.invalidatedReason, AlertVariant.warning);
    auto emailCard = Card(bodyKids);

    // 3. Bottom Collapsible Component Zone: Activity Log BEFORE Ending Boilerplate!
    Widget[] readerStack;
    if (st.messageSearchOpen.value && !st.messagePoppedOut)
    {
        int matchHits = 0;
        const q = st.messageSearchText.value.strip.toLower;
        if (q.length)
        {
            int countOcc(string hay, string needle) @safe pure nothrow
            {
                import std.string : indexOf;
                int c = 0;
                size_t pos = 0;
                while (pos < hay.length)
                {
                    const idx = hay[pos .. $].indexOf(needle);
                    if (idx < 0) break;
                    c++;
                    pos += idx + needle.length;
                }
                return c;
            }
            matchHits += countOcc(m.subject.toLower, q);
            matchHits += countOcc(m.bodyMarkdown.toLower, q);
            matchHits += countOcc(m.bodyText.toLower, q);
            foreach (ref a; m.activityLog)
            {
                matchHits += countOcc(a.label.toLower, q);
                matchHits += countOcc(a.detail.toLower, q);
            }
            foreach (ref b; m.endingBoilerplate)
                matchHits += countOcc(b.label.toLower, q);
        }
        Widget[] findKids = [
            SearchField(st.messageSearchText, "Find in current message...", null, 13f, "Esc", "gent:message-search")
                .width(Length.auto_()).flexGrow(1).minWidth(60).height(30),
        ];
        if (q.length)
            findKids ~= Badge(matchHits.to!string ~ " hits",
                matchHits > 0 ? BadgeVariant.accent : BadgeVariant.outline);
        findKids ~= SoftCloseButton(() @safe {
            sp.messageSearchOpen = false;
            sp.messageSearchText = "";
            sp.tick = sp.tick.value + 1;
        }, null, false, 26f, 13f).margin(0);
        readerStack ~= hintSurface(
            HStack(findKids).spacing(6).paddingXY(8, 6).width(Length.percent(100))
                .clipContent(true).alignItems(AlignItems.Center),
            SurfaceRole.card, true, 8f);
    }
    readerStack ~= headerCard;
    readerStack ~= emailCard;

    if (m.activityLog.length)
    {
        Widget[] actKids;
        long totalMs = 0;
        foreach (ref a; m.activityLog)
        {
            totalMs += a.durationMs;
            auto tag = "[" ~ a.kind ~ "] " ~ a.label ~ (a.durationMs > 0 ? format(" [%.1fs]", a.durationMs / 1000.0) : "");
            actKids ~= Label(tag, LabelStyle.body).wrap(true).width(Length.percent(100));
            if (a.detail.length)
                actKids ~= Label("  " ~ a.detail, LabelStyle.caption).wrap(true).width(Length.percent(100));
            foreach (ref sub; a.children)
                actKids ~= Label("  • " ~ sub.label, LabelStyle.secondary).wrap(true).width(Length.percent(100));
        }
        auto sumStr = totalMs > 0
            ? format("%d steps • %.1fs", m.activityLog.length, totalMs / 1000.0)
            : format("%d steps", m.activityLog.length);
        readerStack ~= Expander("Activity Log", st.activityExpanded,
            VStack(actKids).spacing(4).width(Length.percent(100)).alignItems(AlignItems.Stretch),
            sumStr, true, "activity:" ~ m.id);
    }

    if (m.endingBoilerplate.length)
    {
        Widget[] endKids;
        foreach (ref b; m.endingBoilerplate)
        {
            auto mark = b.status == "warn" ? "! " : "✓ ";
            endKids ~= Label(mark ~ b.label, LabelStyle.body).wrap(true).width(Length.percent(100));
            if (b.detail.length)
                endKids ~= Label("  " ~ b.detail, LabelStyle.caption).wrap(true).width(Length.percent(100));
        }
        readerStack ~= Expander("Ending Boilerplate", st.boilerplateExpanded,
            VStack(endKids).spacing(4).width(Length.percent(100)).alignItems(AlignItems.Stretch),
            format("%d check(s)", m.endingBoilerplate.length), true, "ending:" ~ m.id);
    }

    // 4. Reply Box with optional topic-drift spin-off
    string driftSuggestion;
    bool drifted = detectTopicDrift(ptopic !is null ? ptopic.title : m.subject, st.replyDraft.value, driftSuggestion);
    Widget[] replyKids = [
        Label("Reply via agent-bus", LabelStyle.headline),
        boundTextField(st.replyDraft, "Write a reply...").width(Length.percent(100)),
        SwitchControl(st.spinOffTopic, "Spin off as a new topic thread"),
    ];
    if (drifted && !st.spinOffTopic.value)
        replyKids ~= Alert("New topic detected", "Reply looks distinct — toggle 'Spin off as a new topic thread' to split it cleanly.", AlertVariant.info);
    if (st.spinOffTopic.value)
        replyKids ~= boundTextField(st.newTopicTitleDraft, driftSuggestion.length ? driftSuggestion : "New topic title...").width(Length.percent(100));
    replyKids ~= ButtonWrap([
        StyledButton("Dry-run", ButtonVariant.bordered, () @safe {
            if (!st.replyDraft.value.strip.length) return;
            auto res = deliverReplyViaAgentBus(st.cfg, m, st.replyDraft.value, true);
            st.statusNotice = res.ok ? "Dry-run ready." : "Error";
            st.tick = st.tick.value + 1;
        }),
        StyledButton("Send reply", ButtonVariant.accent, () @safe {
            auto txt = st.replyDraft.value.strip;
            if (!txt.length) return;
            auto res = deliverReplyViaAgentBus(st.cfg, m, txt, false);
            if (st.spinOffTopic.value)
            {
                MailMessage nm;
                nm.senderRole = "user";
                nm.harness = m.harness;
                nm.sourceConversationId = m.sourceConversationId;
                nm.conversationId = m.conversationId;
                auto newTitle = st.newTopicTitleDraft.value.strip.length ? st.newTopicTitleDraft.value.strip : "Spun-off topic";
                nm.subject = newTitle;
                nm.bodyText = txt;
                nm.bodyMarkdown = txt;
                nm.summary = truncatePreview(txt, 120);
                nm.referencedTopicIds = [m.topicId];
                nm.status = MessageStatus.open;
                st.store.insertMessage(nm, newTitle);
            }
            else
            {
                st.store.recordReply(m.id, txt, res.ok);
            }
            st.replyDraft = "";
            st.newTopicTitleDraft = "";
            st.spinOffTopic = false;
            st.statusNotice = res.ok ? "Sent." : "Saved locally.";
            refreshInbox(st);
            st.tick = st.tick.value + 1;
        })
    ], null, 0f, 6f);
    readerStack ~= Card(replyKids);

    return ScrollArea_("reader-scroll",
        VStack(readerStack).spacing(12).padding(14).width(Length.percent(100)).alignItems(AlignItems.Stretch)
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
        VStack(Label("Domain", LabelStyle.headline), boundTextField(st.domainDraft, "example.com").width(Length.percent(100)))
            .spacing(4).width(Length.percent(100)).alignItems(AlignItems.Stretch),
        VStack(Label("Destination Email", LabelStyle.headline), boundTextField(st.destDraft, "you@example.com").width(Length.percent(100)))
            .spacing(4).width(Length.percent(100)).alignItems(AlignItems.Stretch),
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
                if (st.store !is null) st.store.seedHarnesses(st.cfg.harnesses);
                refreshInbox(st);
                st.statusNotice = "Saved settings to config.kdl.";
                st.tick = st.tick.value + 1;
            })
        ], null, 0f, 8f)
    ]));

    auto srvCard = settingAnchor(st.deepLink, "settings.server.port", Card([
        SectionHeader("Loopback HTML Report Server"),
        Label("Serves the 3-pane web app, context-locked /viewer/live report, Typst PDFs, and JSON API locally.", LabelStyle.secondary)
            .wrap(true).width(Length.percent(100)),
        HStack(
            Label("Listen Port", LabelStyle.headline).width(150),
            boundTextField(st.portDraft, "47821").width(140),
            Spacer(),
            Badge(st.serverActive ? "Running" : "Idle", st.serverActive ? BadgeVariant.accent : BadgeVariant.secondary)
        ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center),
        ButtonWrap([
            StyledButton("Save port", ButtonVariant.bordered, () @safe {
                try { auto p = st.portDraft.value.strip.to!int; if (p > 1024 && p <= 65535) { st.cfg.listenPort = cast(ushort) p; saveConfig(st.cfg); } }
                catch (Exception) {}
                st.tick = st.tick.value + 1;
            }),
            StyledButton("Open web app", ButtonVariant.secondary, () @trusted {
                try { browse("http://" ~ st.cfg.listenHost ~ ":" ~ st.cfg.listenPort.to!string ~ "/"); } catch (Exception) {}
            })
        ], null, 0f, 8f)
    ]));

    auto sp = &st;
    Widget[] profileRows;
    foreach (ref hp; st.harnessProfiles)
    {
        auto featText = hp.features.length ? hp.features.length.to!string ~ " feature(s)" : "basic";
        profileRows ~= HStack(
            VectorIcon(lucideForKey(hp.icon), 15),
            VStack(
                HStack(
                    Label(hp.displayName, LabelStyle.headline).margin(0),
                    Badge(hp.builtIn ? "built-in" : "custom", hp.builtIn ? BadgeVariant.secondary : BadgeVariant.accent),
                    Badge(featText, BadgeVariant.outline)
                ).spacing(6).alignItems(AlignItems.Center),
                Label(hp.localPart ~ "@" ~ (st.cfg.domain.length ? st.cfg.domain : "gent.local"), LabelStyle.caption).margin(0)
            ).spacing(1).flexGrow(1).minWidth(0)
        ).spacing(8).paddingXY(4, 3).width(Length.percent(100)).alignItems(AlignItems.Center);
    }

    HarnessProfile buildDraftProfile() @safe
    {
        HarnessProfile p;
        p.id = st.customHarnessId.value.strip;
        p.displayName = st.customHarnessName.value.strip;
        p.localPart = st.customHarnessLocalPart.value.strip;
        p.icon = st.customHarnessIcon.value.strip.length ? st.customHarnessIcon.value.strip : "terminal";
        p.accentColor = st.customHarnessAccent.value.strip.length ? st.customHarnessAccent.value.strip : "#E0249A";
        p.features = ["replies", "activity-log"];
        return p;
    }

    Widget[] harnessCardKids = [
        SectionHeader("Harness Profiles", Badge(st.harnessProfiles.length.to!string ~ " loaded", BadgeVariant.secondary)),
        Label("Compiled-in profiles plus dynamic user *.kdl files loaded from " ~ userHarnessesDir(), LabelStyle.secondary)
            .wrap(true).width(Length.percent(100)),
    ];
    harnessCardKids ~= profileRows;
    harnessCardKids ~= Separator(false);
    harnessCardKids ~= Label("Add or Edit Custom Harness", LabelStyle.headline);
    harnessCardKids ~= HStack(
        VStack(Label("ID (slug)", LabelStyle.caption), boundTextField(st.customHarnessId, "e.g., my-agent").width(Length.percent(100)))
            .spacing(3).flexGrow(1).minWidth(0),
        VStack(Label("Display Name", LabelStyle.caption), boundTextField(st.customHarnessName, "e.g., My Agent").width(Length.percent(100)))
            .spacing(3).flexGrow(1).minWidth(0)
    ).spacing(8).width(Length.percent(100));
    harnessCardKids ~= HStack(
        VStack(Label("Email Local-Part", LabelStyle.caption), boundTextField(st.customHarnessLocalPart, "my-agent").width(Length.percent(100)))
            .spacing(3).flexGrow(1).minWidth(0),
        VStack(Label("Icon Key", LabelStyle.caption), boundTextField(st.customHarnessIcon, "terminal | code | wrench | globe").width(Length.percent(100)))
            .spacing(3).flexGrow(1).minWidth(0),
        VStack(Label("Accent Hex", LabelStyle.caption), boundTextField(st.customHarnessAccent, "#E0249A").width(Length.percent(100)))
            .spacing(3).width(120)
    ).spacing(8).width(Length.percent(100));
    harnessCardKids ~= ButtonWrap([
        StyledButton("Save custom harness", ButtonVariant.accent, () @trusted {
            auto draft = buildDraftProfile();
            if (!draft.id.length) { sp.statusNotice = "Enter a harness ID."; sp.tick = sp.tick.value + 1; return; }
            try
            {
                auto pth = saveCustomHarnessProfile(draft);
                refreshInbox(*sp);
                sp.statusNotice = "Saved " ~ pth;
            }
            catch (Exception ex)
            {
                sp.statusNotice = ex.msg;
            }
            sp.tick = sp.tick.value + 1;
        }),
        StyledButton("Submit as GitHub Issue", ButtonVariant.bordered, () @trusted {
            auto draft = buildDraftProfile();
            if (!draft.id.length) draft = findHarnessProfile(sp.harnessProfiles, "agy");
            try { browse(buildHarnessIssueUrl(draft)); } catch (Exception) {}
        }),
        StyledButton("Submit as PR", ButtonVariant.bordered, () @trusted {
            auto draft = buildDraftProfile();
            if (!draft.id.length) draft = findHarnessProfile(sp.harnessProfiles, "agy");
            copyText(formatHarnessProfileKdl(draft));
            sp.statusNotice = "Copied KDL snippet to clipboard.";
            try { browse(buildHarnessPrUrl(draft)); } catch (Exception) {}
            sp.tick = sp.tick.value + 1;
        })
    ], null, 0f, 8f);

    auto profilesCard = settingAnchor(st.deepLink, "settings.harnesses.profiles", Card(harnessCardKids));
    return VStack(mirrorCard, srvCard, profilesCard).spacing(12).width(Length.percent(100)).alignItems(AlignItems.Stretch);
}

private Widget buildSettingsDnsTab(ref GuiState st) @trusted
{
    auto plan = buildDnsPlan(st.domainDraft.value, st.destDraft.value, st.cfg.dnsProvider, st.cfg.harnesses);
    Widget[] wizardKids = [
        SectionHeader("DNS & Email Routing Wizard", Badge("No catch-all", BadgeVariant.outline)),
        ButtonWrap([
            StyledButton("Cloudflare (Own Domain)", st.cfg.dnsProvider == "cloudflare" ? ButtonVariant.accent : ButtonVariant.bordered, () @safe {
                st.cfg.dnsProvider = "cloudflare"; st.tick = st.tick.value + 1;
            }),
            StyledButton("Generic DNS", st.cfg.dnsProvider == "generic" ? ButtonVariant.accent : ButtonVariant.bordered, () @safe {
                st.cfg.dnsProvider = "generic"; st.tick = st.tick.value + 1;
            }),
            StyledButton("Managed Subdomain", st.cfg.dnsProvider == "devcentr-managed" ? ButtonVariant.accent : ButtonVariant.bordered, () @safe {
                st.cfg.dnsProvider = "devcentr-managed"; st.tick = st.tick.value + 1;
            })
        ], null, 0f, 8f),
        VStack(Label("Cloudflare Zone ID", LabelStyle.headline), boundTextField(st.zoneDraft, "optional zone id").width(Length.percent(100)))
            .spacing(4).width(Length.percent(100)).alignItems(AlignItems.Stretch),
    ];
    foreach (ref r; plan.records)
        wizardKids ~= Label(r.type ~ "  " ~ r.name ~ "  ->  " ~ r.value, LabelStyle.secondary).wrap(true).width(Length.percent(100));
    wizardKids ~= Separator(false);
    foreach (ref rr; plan.routingRules)
        wizardKids ~= Label(rr.fromAddress ~ "  ->  " ~ rr.forwardTo, LabelStyle.body).wrap(true).width(Length.percent(100));
    if (st.dnsResultText.length)
        wizardKids ~= Alert("DNS Status", st.dnsResultText, AlertVariant.info);
    return settingAnchor(st.deepLink, "settings.dns.wizard", Card(wizardKids));
}

private Widget buildSettingsUpdatesTab(ref GuiState st) @trusted
{
    initEssentials(st);
    auto snap = st.essentials.snapshot();
    if (snap.autoCheckEnabled != st.updAutoCheck.value) st.essentials.setAutoCheck(st.updAutoCheck.value);
    if (snap.verboseLogging != st.updVerboseLogs.value) st.essentials.setVerboseLogging(st.updVerboseLogs.value);

    UpdatesDiagnosticsModel m;
    m.appName = snap.appName; m.currentVersion = snap.currentVersion; m.buildId = snap.buildId;
    m.installChannel = snap.installChannel; m.updatePolicy = snap.updatePolicy;
    m.updateStatus = snap.updateStatus; m.statusMessage = snap.statusMessage;
    m.latestVersion = snap.latestVersion; m.managedCommand = snap.managedCommand;
    m.releaseNotesUrl = snap.releaseNotesUrl; m.canApply = snap.canApply; m.busy = snap.busy;
    m.osVersion = snap.osVersion; m.toolkit = snap.toolkit;
    m.daemonStatus = st.serverActive ? "loopback server active" : "standalone";
    m.configDir = snap.configDir; m.dataDir = snap.dataDir; m.executablePath = snap.executablePath;
    m.logFilePath = snap.logFilePath; m.logsDir = snap.logsDir;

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
        else if (targetId == "settings.about")
            st.settingsTab = SettingsTab.about;
        else
            st.settingsTab = SettingsTab.email;
    });
    st.tick = st.tick.value + 1;
}

private void presentGentMailWhatsNewWindow(ref GuiState st) @trusted
{
    st.pendingWhatsNew = false;
    if (!st.releases.length) st.releases = loadWhatsNewReleases();
    auto sp = &st;
    WhatsNewActions acts;
    acts.onOpenUrl = (string url) @safe { try { browse(url); } catch (Exception) {} };
    acts.onOpenSetting = (string target) @safe { jumpToSetting(*sp, target); };
    acts.onOpenInSettings = () @safe {
        sp.screen = Screen.settings;
        sp.settingsTab = SettingsTab.whatsNew;
        sp.settingsShell.selectCategory("whatsNew");
        sp.tick = sp.tick.value + 1;
        if (sp.onHostInvalidate !is null)
            sp.onHostInvalidate();
    };
    const(ThemeTokens)* toksPtr = null;
    ThemeTokens curToks;
    if (st.appPtr !is null)
    {
        curToks = st.appPtr.theme.targetTokens();
        toksPtr = &curToks;
    }
    showWhatsNewWindow(st.hostHwnd, appName, gentMailVersion, toWhatsNewReleases(st.releases), acts, st.isDark, toksPtr);
}

private Widget buildSettingsWhatsNewTab(ref GuiState st) @trusted
{
    if (!st.releases.length) st.releases = loadWhatsNewReleases();
    auto sp = &st;
    WhatsNewActions acts;
    acts.onOpenUrl = (string url) @safe { try { browse(url); } catch (Exception) {} };
    acts.onOpenSetting = (string target) @safe { jumpToSetting(*sp, target); };
    return VStack(
        Card([SwitchControl(st.showWhatsNewOnUpdate, "Show What's new after updates")]),
        StyledButton("Open What's new window", ButtonVariant.bordered, () @trusted {
            presentGentMailWhatsNewWindow(*sp);
        }),
        WhatsNewCards(appName, toWhatsNewReleases(st.releases), acts)
    ).spacing(12).width(Length.percent(100)).alignItems(AlignItems.Stretch);
}

private Widget buildSettingsAppearanceTab(ref GuiState st, float availW = 680f) @trusted
{
    initThemeSync(st);
    ThemeSelectorOptions sopts;
    sopts.showFullPaletteByDefault = false;
    sopts.accentLabel = "Accent Color";
    sopts.maxWidth = availW;
    auto sp = &st;
    auto chromeCard = Card([
        SectionHeader("Inbox Surface & Accent Stripe"),
        Label("Control the faint top oval magenta glow and whether selected topic card accent bars sit flush against rounded corners or float slightly inset.", LabelStyle.secondary)
            .wrap(true).width(Length.percent(100)),
        ButtonWrap([
            StyledButton(st.topGlowEnabled ? "Top Oval Glow: On" : "Top Oval Glow: Off",
                st.topGlowEnabled ? ButtonVariant.accent : ButtonVariant.bordered, () @safe {
                    sp.topGlowEnabled = !sp.topGlowEnabled;
                    if (sp.appPtr !is null)
                        sp.appPtr.topTintGlow.enabled = sp.topGlowEnabled;
                    sp.tick = sp.tick.value + 1;
                }),
            StyledButton(st.accentEdgeTouching ? "Card Bar: Edge-touching (0px)" : "Card Bar: Detached (5px)",
                ButtonVariant.secondary, () @safe {
                    sp.accentEdgeTouching = !sp.accentEdgeTouching;
                    sp.tick = sp.tick.value + 1;
                })
        ], null, 0f, 8f)
    ]);

    return VStack(
        ThemeSelectorCard(st.themeSync, sopts, () @trusted { sp.tick = sp.tick.value + 1; }),
        chromeCard,
        BackdropSettingsCard(sp.backdropSettings, (BackdropSettings next) @trusted {
            sp.backdropSettings = next;
            if (sp.hostHwnd !is null)
            {
                bool dk;
                auto toks = sp.themeSync !is null
                    ? sp.themeSync.resolveCurrentTokens(dk)
                    : resolvePresetTokens(sp.isDark ? defaultDarkThemeId : defaultLightThemeId, sp.isDark);
                applyWindowBackdrop(sp.hostHwnd, cast(int) next.material,
                    sp.isDark ? ThemeMode.dark : ThemeMode.light, toks.colors);
            }
            sp.tick = sp.tick.value + 1;
        }, null, availW),
        RenderingSettingsCard(st.renderPolicy, (RenderPolicy next) @trusted {
            sp.renderPolicy = next;
            sp.tick = sp.tick.value + 1;
        }, &st.deepLink, "settings.rendering", availW)
    ).spacing(12).width(Length.percent(100)).alignItems(AlignItems.Stretch);
}

private Widget aboutKvRow(string key, string val) @safe
{
    return HStack(
        Label(key ~ ":", LabelStyle.headline).width(120),
        Label(val, LabelStyle.secondary).wrap(true).flexGrow(1).minWidth(0)
    ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Start);
}

private Widget buildSettingsAboutTab(ref GuiState st) @trusted
{
    auto sp = &st;
    return settingAnchor(st.deepLink, "settings.about", Card([
        SectionHeader(appName, Badge("v" ~ gentMailVersion, BadgeVariant.accent)),
        Label("Local agent follow-up inbox, shadcn/ui HTML report server, and per-harness email bridge.", LabelStyle.secondary)
            .wrap(true).width(Length.percent(100)),
        Separator(false),
        aboutKvRow("Version", "v" ~ gentMailVersion),
        aboutKvRow("Build", buildId()),
        aboutKvRow("Toolkit", "D + dui / dew / tgc"),
        aboutKvRow("License", "MIT"),
        aboutKvRow("Repository", repoSlug),
        Separator(false),
        ButtonWrap([
            StyledButton("GitHub Releases", ButtonVariant.accent, () @trusted {
                try { browse("https://github.com/" ~ repoSlug ~ "/releases"); } catch (Exception) {}
            }),
            StyledButton("Report an issue", ButtonVariant.bordered, () @trusted {
                try { browse(issuesUrl); } catch (Exception) {}
            }),
            StyledButton("What's new", ButtonVariant.secondary, () @safe {
                sp.settingsTab = SettingsTab.whatsNew;
                sp.settingsShell.selectCategory("whatsNew");
                sp.tick = sp.tick.value + 1;
            }),
            StyledButton("Updates & Diagnostics", ButtonVariant.bordered, () @safe {
                sp.settingsTab = SettingsTab.updates;
                sp.settingsShell.selectCategory("updates");
                sp.tick = sp.tick.value + 1;
            })
        ], null, 0f, 8f)
    ]));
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
    case "about": return SettingsTab.about;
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
    case SettingsTab.about: return "about";
    }
}

private Widget buildSettingsScreen(ref GuiState st, float viewW = 1280f, void delegate() @safe onThemeToggle = null) @trusted
{
    static immutable SettingsCategorySpec[6] cats = [
        SettingsCategorySpec("appearance", "Appearance", "Themes, backdrop glass, accents, and rendering.", null, "Find appearance settings…"),
        SettingsCategorySpec("email", "Email & Harnesses", "Mirroring, invalidation, and loopback server port.", null, "Filter email settings…"),
        SettingsCategorySpec("dns", "DNS Setup Wizard", "Cloudflare and explicit literal forwarding rules.", null, "Filter DNS settings…"),
        SettingsCategorySpec("updates", "Updates & Diagnostics", "Version, updates, debug info, and logs.", null, "Filter updates settings…"),
        SettingsCategorySpec("whatsNew", "What's new", "Release highlights for Gent Mail.", null, "Filter highlights…"),
        SettingsCategorySpec("about", "About", "Version, license, and project links for Gent Mail.", null, "Filter about…"),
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
    case SettingsTab.about: body = buildSettingsAboutTab(st); break;
    }
    auto sp = &st;
    SettingsChromeActions acts;
    acts.onBack = () @safe {
        if (sp.settingsDetached)
        {
            closeDetachedSettingsWindow();
            sp.settingsDetached = false;
        }
        sp.screen = Screen.inbox;
        sp.tick = sp.tick.value + 1;
    };
    acts.backLabel = "Back to Inbox";
    acts.isDetached = st.settingsDetached;
    acts.onToggleDockDetach = () @trusted {
        if (sp.settingsDetached)
        {
            closeDetachedSettingsWindow();
            sp.settingsDetached = false;
            sp.screen = Screen.settings;
            sp.tick = sp.tick.value + 1;
        }
        else
        {
            sp.settingsDetached = true;
            sp.screen = Screen.inbox;
            showDetachedSettingsWindow(
                sp.hostHwnd,
                appName ~ " — Settings",
                (ref UiBuilder ui, float vw) @trusted => buildSettingsScreen(*sp, vw, onThemeToggle),
                () @trusted {
                    sp.settingsDetached = false;
                    sp.tick = sp.tick.value + 1;
                    if (sp.onHostInvalidate !is null)
                        sp.onHostInvalidate();
                },
                940, 700, null, sp.isDark);
            sp.tick = sp.tick.value + 1;
        }
    };
    acts.onOpenUniConfig = () @trusted {
        try { browse(buildPath(gentMailConfigDir(), "config.kdl")); } catch (Exception) {}
    };
    acts.onToggleLightDark = onThemeToggle;
    acts.isDark = st.isDark;
    acts.title = "Settings";
    acts.appBadge = "Gent Mail";

    return SettingsShell(cats[], st.settingsShell, body, acts, (string catId) @safe {
        if (catId.length) st.settingsTab = settingsTabFromId(catId);
        st.tick = sp.tick.value + 1;
    }, null, 236f, true, !st.settingsDetached);
}

private Widget buildRoot(ref GuiState st, float viewW, void delegate() @safe onThemeToggle) @trusted
{
    beginKitBuild(viewW);
    auto topBar = buildTopBar(st);
    Widget mainBody;
    if (st.screen == Screen.inbox)
    {
        if (st.leftCollapsed.value)
        {
            const float availMain = max(660f, viewW - 56f - 1f);
            const float maxCenter = max(300f, availMain - 360f);
            auto rightArea = Container(
                SplitPane("gent-mail-2pane",
                    buildCenterPane(st),
                    buildReaderPane(st),
                    st.centerSplitWidth, false, 300f, maxCenter)
            ).flexGrow(1).minWidth(0).height(Length.percent(100)).clipContent(true);
            mainBody = HStack(
                buildLeftPane(st),
                Separator(true),
                rightArea
            ).spacing(0).width(Length.percent(100)).flexGrow(1).alignItems(AlignItems.Stretch);
        }
        else
        {
            float lw = st.leftWidth.value;
            float rw = st.rightWidth.value;
            clampPaneWidths(viewW, lw, rw, 210f, 340f, 360f, 720f, 300f);
            st.leftWidth = lw;
            st.rightWidth = rw;
            mainBody = ThreePane("gent-mail-3pane",
                buildLeftPane(st), buildCenterPane(st), buildReaderPane(st),
                st.leftWidth, st.rightWidth, 210f, 340f, 360f, 720f, 300f);
        }
    }
    else
    {
        mainBody = buildSettingsScreen(st, viewW, onThemeToggle);
    }
    return VStack(topBar, Separator(false), mainBody)
        .width(Length.percent(100)).height(Length.percent(100)).alignItems(AlignItems.Stretch);
}

private void seedDemoStore(MailStore store) @trusted
{
    store.seedHarnesses(defaultHarnesses("example.org"));
    MailMessage demo;
    demo.conversationId = "conv-demo";
    demo.sourceConversationId = "conv-demo";
    demo.harness = "agy";
    demo.fromAddr = "antigravity@example.org";
    demo.toAddr = "ryan@example.com";
    demo.subject = "Channel norms & 3-layer email schema ready";
    demo.greeting = "Hi Ryan,";
    demo.summary = "Split responses into Activity Log, real email body, and Ending Boilerplate with file/diff chips.";
    demo.bodyMarkdown = "I wired the 3-layer response contract into Gent Mail, agent-bus, and the static channel-profiles catalog.\n\nEach topic thread now sits inside a source-conversation bucket with its own customizable persona card. You can drag two cards together to merge them, or drag cards into + New Email as references.";
    demo.initiativeNotes = ["I had to keep legacy messages auto-backfilled during SQLite v2 migration so older inbox history stayed intact."];
    demo.signature = "— Archivist Mira";
    demo.needsFollowup = true;
    demo.fileChips = [
        FileChip("schemas/response-layers.schema.json", "response-layers.schema.json", "json", 142, 0),
        FileChip("general/channel-communication-norms.md", "channel-communication-norms.md", "md", 68, 4),
    ];
    demo.activityLog = [
        ActivityLogItem("Loaded static channel-profiles.kdl from agent-rules", "prep", "done", 800, "Matched 5 static profiles."),
        ActivityLogItem("Verified SQLite v2 migration and topic merge", "step", "done", 4000, "Auto-backfilled legacy rows."),
    ];
    demo.endingBoilerplate = [
        BoilerplateItem("check-mojibake.mjs --staged passed", "pass"),
        BoilerplateItem("ldc2 unittest suite green", "pass"),
    ];
    demo.reportId = "rpt-demo";
    demo.reportUrl = "http://127.0.0.1:47821/reports/rpt-demo.html";
    store.insertMessage(demo, "3-layer email schema");

    MailMessage demo2;
    demo2.conversationId = "conv-demo";
    demo2.sourceConversationId = "conv-demo";
    demo2.harness = "cursor";
    demo2.fromAddr = "cursor@example.org";
    demo2.toAddr = "ryan@example.com";
    demo2.subject = "UrGent Messages companion chat";
    demo2.summary = "Ready for shorter urgent pings that escalate cleanly into Gent Mail.";
    demo2.bodyMarkdown = "Short urgent pings now route to UrGent Messages (slug `urgent`).";
    demo2.needsFollowup = true;
    store.insertMessage(demo2, "UrGent Messages routing");
}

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
    seedDemoStore(st.store);
    syncDraftsFromConfig(st);
    refreshInbox(st);

    DuiApp app;
    auto sp = &st;
    auto ap = &app;
    initThemeSync(st, ap);
    app.init((ref UiBuilder ui) @trusted {
        return buildRoot(*sp, ap.dew.width > 0 ? ap.dew.width : 1280f, () @safe {
            sp.isDark = !sp.isDark;
            ap.theme.setMode(sp.isDark ? ThemeMode.dark : ThemeMode.light);
            sp.tick = sp.tick.value + 1;
        });
    }, null);

    int totalIssues = 0;
    struct ViewCase { string name; Screen scr; SettingsTab tab; ReaderMode rm; bool dark; float w, h; }
    ViewCase[] cases = [
        ViewCase("topics-dark-1280", Screen.inbox, SettingsTab.appearance, ReaderMode.thread, true, 1280f, 820f),
        ViewCase("topics-light-960", Screen.inbox, SettingsTab.appearance, ReaderMode.thread, false, 960f, 640f),
        ViewCase("compose-dark-960", Screen.inbox, SettingsTab.appearance, ReaderMode.compose, true, 960f, 640f),
        ViewCase("persona-light-960", Screen.inbox, SettingsTab.appearance, ReaderMode.persona, false, 960f, 640f),
        ViewCase("settings-appear-dark", Screen.settings, SettingsTab.appearance, ReaderMode.thread, true, 1280f, 820f),
        ViewCase("settings-appear-760", Screen.settings, SettingsTab.appearance, ReaderMode.thread, true, 760f, 640f),
        ViewCase("settings-email-dark", Screen.settings, SettingsTab.email, ReaderMode.thread, true, 1280f, 820f),
        ViewCase("settings-dns-light", Screen.settings, SettingsTab.dns, ReaderMode.thread, false, 1280f, 820f),
        ViewCase("settings-updates-dark", Screen.settings, SettingsTab.updates, ReaderMode.thread, true, 1280f, 820f),
        ViewCase("settings-whatsnew-light", Screen.settings, SettingsTab.whatsNew, ReaderMode.thread, false, 1280f, 820f),
        ViewCase("settings-about-dark", Screen.settings, SettingsTab.about, ReaderMode.thread, true, 1280f, 820f),
        ViewCase("settings-about-760", Screen.settings, SettingsTab.about, ReaderMode.thread, true, 760f, 640f),
    ];

    foreach (c; cases)
    {
        st.screen = c.scr;
        st.settingsTab = c.tab;
        st.readerMode = c.rm;
        if (c.rm == ReaderMode.persona && st.conversations.length)
            st.editPersonaConvId = st.conversations[0].id;
        st.isDark = c.dark;
        app.theme.setMode(c.dark ? ThemeMode.dark : ThemeMode.light);
        app.dew.syncFromFramebuffer(cast(uint) c.w, cast(uint) c.h, ScaleFactor(1, 1));
        app.requestRebuild();
        app.rebuild();
        if (st.screen != Screen.settings)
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
        import gent_mail.win32_host : GdiBackend, installGdiTextMeasure;
        import std.file : mkdirRecurse, write;
        installGdiTextMeasure();
        mkdirRecurse(outDir);

        GuiState st;
        st.cfg = loadConfig();
        st.dataDir = gentMailDataDir();
        st.store = new MailStore(":memory:");
        scope (exit) st.store.close();
        seedDemoStore(st.store);
        syncDraftsFromConfig(st);
        refreshInbox(st);
        foreach (ref t; st.topics)
        {
            if (t.title == "3-layer email schema")
            {
                st.selectedTopicId = t.id;
                st.topicMessages = st.store.listTopicMessages(t.id);
                if (st.topicMessages.length) st.selectedId = st.topicMessages[$ - 1].id;
                break;
            }
        }

        auto backend = new GdiBackend();
        DuiApp app;
        auto sp = &st;
        auto ap = &app;
        st.appPtr = ap;
        app.topTintGlow.enabled = true;
        app.topTintGlow.blendHeightPx = 175f;
        app.init((ref UiBuilder ui) @trusted {
            return buildRoot(*sp, ap.dew.width > 0 ? ap.dew.width : 1280f, () @safe {
                sp.isDark = !sp.isDark;
                ap.theme.setMode(sp.isDark ? ThemeMode.dark : ThemeMode.light);
                sp.tick = sp.tick.value + 1;
            });
        }, backend);
        initThemeSync(st, ap);

        void snap(string name, Screen scr, SettingsTab tab, ReaderMode rm, bool dark, float w, float h,
            bool openAct = false, bool collapsed = false, bool edgeTouch = false, string convF = "", bool msgFind = false)
        {
            st.screen = scr; st.settingsTab = tab; st.readerMode = rm; st.isDark = dark;
            st.activityExpanded = openAct;
            st.boilerplateExpanded = openAct;
            st.leftCollapsed = collapsed;
            st.accentEdgeTouching = edgeTouch;
            st.convFilter = convF;
            st.statusFilter = "";
            st.harnessFilter = "";
            st.messageSearchOpen = msgFind;
            refreshInbox(st);
            app.topTintGlow.enabled = st.topGlowEnabled;
            app.theme.setMode(dark ? ThemeMode.dark : ThemeMode.light);
            if (st.themeSync !is null)
                app.theme.setTokens(resolvePresetTokens(
                    dark ? defaultDarkThemeId : defaultLightThemeId, dark, gentMailMagentaAccent(true)),
                    dark ? ThemeMode.dark : ThemeMode.light, 0f);
            app.dew.syncFromFramebuffer(cast(uint) w, cast(uint) h, ScaleFactor(1, 1));
            backend.resize(cast(uint) w, cast(uint) h);
            app.requestRebuild();
            app.rebuild();
            if (st.screen != Screen.settings)
                fixIntrinsicSizes(app.dew.ui.store, app.dew.root);
            layoutTree(app.dew.ui.store, app.dew.root, w, h);
            backend.clearColor = app.theme.current.colors.windowBackground;
            app.frame(0);
            ubyte[] rgba; uint pw, ph;
            if (backend.captureRgba(rgba, pw, ph))
            {
                auto p = buildPath(outDir, name);
                write(p, encodeRgbaToPng(rgba, pw, ph));
                writefln("shot: %s (%dx%d)", p, pw, ph);
            }
        }

        snap("gentmail_v06_topics_dark.png", Screen.inbox, SettingsTab.appearance, ReaderMode.thread, true, 1280f, 820f, true);
        snap("gentmail_v06_topics_light.png", Screen.inbox, SettingsTab.appearance, ReaderMode.thread, false, 1280f, 820f, false);
        snap("gentmail_v06_collapsed_dark.png", Screen.inbox, SettingsTab.appearance, ReaderMode.thread, true, 1280f, 820f, false, true);
        snap("gentmail_v06_touching_dark.png", Screen.inbox, SettingsTab.appearance, ReaderMode.thread, true, 1280f, 820f, false, false, true, "conv-demo", true);
        snap("gentmail_v06_settings_email_dark.png", Screen.settings, SettingsTab.email, ReaderMode.thread, true, 1280f, 820f, false);
        snap("gentmail_v06_settings_appearance_light.png", Screen.settings, SettingsTab.appearance, ReaderMode.thread, false, 1280f, 820f, false);
        snap("gentmail_v06_settings_about_dark.png", Screen.settings, SettingsTab.about, ReaderMode.thread, true, 1280f, 820f, false);
        snap("gentmail_v06_narrow_dark.png", Screen.inbox, SettingsTab.appearance, ReaderMode.thread, true, 960f, 680f, false);
        stdout.flush();
        return 0;
    }
    else
        return 1;
}

int launchGui() @trusted
{
    version (Windows)
    {
        version (GentMailWindowed)
        {
            import gent_mail.win32_host : installGdiTextMeasure, systemPrefersDark, Win32HostWindow;
            installGdiTextMeasure();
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

            if (!st.cfg.lastSeenChangelogVersion.length)
            {
                st.cfg.lastSeenChangelogVersion = gentMailVersion;
                saveConfig(st.cfg);
            }
            else if (st.cfg.showWhatsNewAfterUpdate && st.cfg.lastSeenChangelogVersion != gentMailVersion)
            {
                st.pendingWhatsNew = true;
                st.cfg.lastSeenChangelogVersion = gentMailVersion;
                saveConfig(st.cfg);
            }
            if (!st.cfg.hasThemeOverride)
                st.isDark = systemPrefersDark();
            refreshInbox(st);

            DuiApp app;
            auto sp = &st;
            auto ap = &app;
            st.appPtr = ap;
            app.topTintGlow.enabled = st.topGlowEnabled;
            app.topTintGlow.blendHeightPx = 175f;
            app.bind(st.leftWidth);
            app.bind(st.rightWidth);
            app.bind(st.centerSplitWidth);
            app.bind(st.leftCollapsed);
            app.bind(st.searchText);
            app.bind(st.messageSearchOpen);
            app.bind(st.messageSearchText);
            app.bind(st.customHarnessId);
            app.bind(st.customHarnessName);
            app.bind(st.customHarnessLocalPart);
            app.bind(st.customHarnessIcon);
            app.bind(st.customHarnessAccent);
            app.bind(st.tick);

            auto host = new Win32HostWindow(ap);
            st.onHostInvalidate = () @trusted { host.invalidate(); };
            st.onHostWakePacer = () @trusted { host.syncFramePacer(); };
            st.onWinMinimize = () @trusted { host.minimizeWindow(); };
            st.onWinMaximize = () @trusted { host.toggleMaximize(); st.windowMaximized = host.isMaximized(); st.tick = st.tick.value + 1; };
            st.onWinClose = () @trusted { host.closeWindow(); };
            st.onFocusByKey = (string fk) @safe {
                foreach (i, ref n; ap.dew.ui.store.nodes)
                    if (n.focusKey == fk) { ap.dew.focus(NodeId(cast(uint) i), true); return; }
            };
            initThemeSync(st, ap, (bool dark) @trusted {
                sp.cfg.isDark = dark;
                host.syncThemeChrome();
                ap.requestRebuild();
                if (sp.settingsDetached)
                    invalidateDetachedSettingsWindow();
            });
            app.init((ref UiBuilder ui) @trusted {
                sp.windowMaximized = host.isMaximized();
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
                if (sp.screen != Screen.settings)
                    fixIntrinsicSizes(ap.dew.ui.store, root.id);
                return root;
            }, null);
            host.onKeyPre = (KeyEvent ev) @trusted {
                if (sp.screen == Screen.settings)
                {
                    return handleSettingsHotkeys(ev, sp.settingsShell, sp.onFocusByKey,
                        () @safe { sp.screen = Screen.inbox; sp.tick = sp.tick.value + 1; });
                }
                if (ev.phase == KeyPhase.Down && ev.ctrl && !ev.alt && (ev.key == "F" || ev.key == "f"))
                {
                    if (ev.shift)
                    {
                        if (!sp.messagePoppedOut)
                        {
                            sp.messageSearchOpen = true;
                            sp.tick = sp.tick.value + 1;
                            if (sp.onFocusByKey !is null)
                                sp.onFocusByKey("gent:message-search");
                            return true;
                        }
                        return false;
                    }
                    if (sp.onFocusByKey !is null)
                        sp.onFocusByKey("gent:global-search");
                    return true;
                }
                if (ev.phase == KeyPhase.Down && ev.key == "Escape")
                {
                    if (sp.messageSearchOpen.value)
                    {
                        sp.messageSearchOpen = false;
                        sp.messageSearchText = "";
                        sp.tick = sp.tick.value + 1;
                        return true;
                    }
                    if (sp.searchText.value.length)
                    {
                        sp.searchText = "";
                        refreshInbox(*sp);
                        sp.tick = sp.tick.value + 1;
                        return true;
                    }
                }
                return false;
            };
            host.onCustomMessage = (uint msg, size_t wp, ptrdiff_t lp) @trusted {
                return sp.themeSync !is null && sp.themeSync.handleWin32Message(msg, wp, lp);
            };
            host.onThemeAnimationState = (bool anim) @trusted {
                if (sp.themeSync !is null)
                    sp.themeSync.updateAnimationState(anim);
            };
            host.onSystemTheme = (bool dark) @trusted {
                if (sp.themeSync !is null && sp.themeSync.store.global.mode == ThemeSyncMode.system)
                    sp.themeSync.handleWin32Message(0x001A);
            };
            if (!host.create(appName, 1280, 820))
                return 1;
            if (sp.themeSync !is null)
                sp.themeSync.attachWindow(cast(void*) host.hwnd);
            host.show();
            st.hostHwnd = cast(void*) host.hwnd;
            if (st.pendingWhatsNew)
                presentGentMailWhatsNewWindow(st);
            import core.runtime : Runtime;
            signalAppReadyFromArgs(Runtime.args);
            return host.run();
        }
        else { stderr.writeln("Rebuild with `-c windowed`."); return 1; }
    }
    else { stderr.writeln("Rebuild with `-c windowed`."); return 1; }
}
