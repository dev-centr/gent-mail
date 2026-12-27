module gent_mail.store;

import d2sqlite3 : Database, Row;
import std.algorithm : canFind;
import std.conv : to;
import std.datetime.systime : Clock;
import std.file : exists, mkdirRecurse;
import std.format : format;
import std.path : dirName;
import std.random : uniform;
import std.string : split, strip, toLower;

import gent_mail.model;
import gent_mail.persona : fallbackVisualForTopic, personaForSeed, pickRandomPersona;

string isoNowUtc() @trusted
{
    return Clock.currTime().toUTC().toISOExtString();
}

string newMessageId(string prefix = "gm") @trusted
{
    auto ts = Clock.currTime().toUTC().toUnixTime!long();
    auto r1 = uniform(0u, 0xFFFF_FFFFu);
    auto r2 = uniform(0u, 0xFFFFu);
    return format("%s-%x-%08x%04x", prefix, ts, r1, r2);
}

/// Pure-D heuristic to flag when a reply appears to spin off a new topic.
bool detectTopicDrift(string existingTopicTitle, string replyText, out string suggestedTitle) @safe
{
    suggestedTitle = "";
    auto t = replyText.strip;
    if (t.length < 28)
        return false;
    auto low = t.toLower;
    immutable string[] switchPhrases = [
        "also, separately",
        "on another note",
        "separate topic",
        "new topic",
        "unrelated:",
        "by the way,",
        "different question",
        "spinning off",
    ];
    foreach (p; switchPhrases)
    {
        if (low.canFind(p))
        {
            auto cap = t.length > 48 ? t[0 .. 48] : t;
            suggestedTitle = cap.strip;
            return true;
        }
    }
    // Low lexical overlap on a substantive reply (>80 chars)
    if (t.length >= 80 && existingTopicTitle.strip.length)
    {
        string[] titleWords;
        foreach (w; existingTopicTitle.toLower.split(" "))
            if (w.length >= 4)
                titleWords ~= w;
        if (titleWords.length >= 2)
        {
            int hits = 0;
            foreach (w; titleWords)
                if (low.canFind(w))
                    hits++;
            if (hits == 0)
            {
                auto cap = t.length > 48 ? t[0 .. 48] : t;
                suggestedTitle = cap.strip;
                return true;
            }
        }
    }
    return false;
}

final class MailStore
{
    private Database db;
    const string dbPath;

    this(string path) @trusted
    {
        this.dbPath = path;
        if (path != ":memory:")
        {
            auto parent = dirName(path);
            if (!exists(parent))
                mkdirRecurse(parent);
        }
        db = Database(path);
        db.execute("PRAGMA journal_mode=WAL;");
        db.execute("PRAGMA busy_timeout=5000;");
        initSchema();
        migrateSchemaV2();
    }

    private void initSchema() @trusted
    {
        db.run(`
            CREATE TABLE IF NOT EXISTS messages (
                id TEXT PRIMARY KEY,
                conversation_id TEXT NOT NULL DEFAULT '',
                harness TEXT NOT NULL DEFAULT '',
                from_addr TEXT NOT NULL DEFAULT '',
                to_addr TEXT NOT NULL DEFAULT '',
                subject TEXT NOT NULL DEFAULT '',
                summary TEXT NOT NULL DEFAULT '',
                body_text TEXT NOT NULL DEFAULT '',
                deeplink TEXT NOT NULL DEFAULT '',
                report_id TEXT NOT NULL DEFAULT '',
                report_path TEXT NOT NULL DEFAULT '',
                report_url TEXT NOT NULL DEFAULT '',
                status TEXT NOT NULL DEFAULT 'open',
                needs_followup INTEGER NOT NULL DEFAULT 0,
                invalidated_by TEXT NOT NULL DEFAULT '',
                invalidated_reason TEXT NOT NULL DEFAULT '',
                external_message_id TEXT NOT NULL DEFAULT '',
                gmail_message_id TEXT NOT NULL DEFAULT '',
                in_reply_to TEXT NOT NULL DEFAULT '',
                reply_text TEXT NOT NULL DEFAULT '',
                delivered_via_bus INTEGER NOT NULL DEFAULT 0,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_messages_conv ON messages(conversation_id);
            CREATE INDEX IF NOT EXISTS idx_messages_status ON messages(status);
            CREATE INDEX IF NOT EXISTS idx_messages_harness ON messages(harness);
            CREATE INDEX IF NOT EXISTS idx_messages_created ON messages(created_at DESC);

            CREATE TABLE IF NOT EXISTS harnesses (
                id TEXT PRIMARY KEY,
                display_name TEXT NOT NULL,
                local_part TEXT NOT NULL,
                address TEXT NOT NULL,
                enabled INTEGER NOT NULL DEFAULT 1
            );

            CREATE TABLE IF NOT EXISTS reports (
                id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                harness TEXT NOT NULL DEFAULT '',
                conversation_id TEXT NOT NULL DEFAULT '',
                deeplink TEXT NOT NULL DEFAULT '',
                disk_path TEXT NOT NULL,
                http_url TEXT NOT NULL DEFAULT '',
                created_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS source_conversations (
                id TEXT PRIMARY KEY,
                harness TEXT NOT NULL DEFAULT '',
                title TEXT NOT NULL DEFAULT '',
                persona_name TEXT NOT NULL DEFAULT '',
                persona_archetype TEXT NOT NULL DEFAULT '',
                persona_icon TEXT NOT NULL DEFAULT 'sparkles',
                persona_accent TEXT NOT NULL DEFAULT '#E0249A',
                persona_tagline TEXT NOT NULL DEFAULT '',
                persona_tone_prompt TEXT NOT NULL DEFAULT '',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS topics (
                id TEXT PRIMARY KEY,
                source_conversation_id TEXT NOT NULL,
                harness TEXT NOT NULL DEFAULT '',
                title TEXT NOT NULL DEFAULT '',
                card_image_path TEXT NOT NULL DEFAULT '',
                fallback_icon TEXT NOT NULL DEFAULT 'sparkles',
                fallback_tint TEXT NOT NULL DEFAULT '#3B82F6',
                status TEXT NOT NULL DEFAULT 'open',
                merged_into_topic_id TEXT NOT NULL DEFAULT '',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_topics_conv ON topics(source_conversation_id);

            CREATE TABLE IF NOT EXISTS topic_references (
                message_id TEXT NOT NULL,
                topic_id TEXT NOT NULL,
                PRIMARY KEY (message_id, topic_id)
            );

            CREATE TABLE IF NOT EXISTS ui_state (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL DEFAULT '',
                updated_at TEXT NOT NULL
            );
        `);
    }

    private void ensureColumn(string table, string col, string ddl) @trusted
    {
        bool found;
        foreach (row; db.execute("PRAGMA table_info(" ~ table ~ ")"))
        {
            if (row.peek!string(1) == col)
            {
                found = true;
                break;
            }
        }
        if (!found)
            db.execute("ALTER TABLE " ~ table ~ " ADD COLUMN " ~ col ~ " " ~ ddl);
    }

    private void migrateSchemaV2() @trusted
    {
        ensureColumn("messages", "source_conversation_id", "TEXT NOT NULL DEFAULT ''");
        ensureColumn("messages", "topic_id", "TEXT NOT NULL DEFAULT ''");
        ensureColumn("messages", "sender_role", "TEXT NOT NULL DEFAULT 'agent'");
        ensureColumn("messages", "channel", "TEXT NOT NULL DEFAULT 'gent-mail'");
        ensureColumn("messages", "greeting", "TEXT NOT NULL DEFAULT ''");
        ensureColumn("messages", "signature", "TEXT NOT NULL DEFAULT ''");
        ensureColumn("messages", "body_markdown", "TEXT NOT NULL DEFAULT ''");
        ensureColumn("messages", "initiative_notes_json", "TEXT NOT NULL DEFAULT ''");
        ensureColumn("messages", "activity_log_json", "TEXT NOT NULL DEFAULT ''");
        ensureColumn("messages", "ending_boilerplate_json", "TEXT NOT NULL DEFAULT ''");
        ensureColumn("messages", "file_chips_json", "TEXT NOT NULL DEFAULT ''");
        ensureColumn("messages", "referenced_topics_json", "TEXT NOT NULL DEFAULT ''");
        ensureColumn("messages", "typst_pdf_path", "TEXT NOT NULL DEFAULT ''");

        // Backfill legacy rows with empty source_conversation_id / topic_id
        struct LegacyRow { string id, cid, harness, subj, status, created; }
        LegacyRow[] legacy;
        foreach (row; db.execute("SELECT id, conversation_id, harness, subject, status, created_at FROM messages WHERE source_conversation_id = '' OR topic_id = ''"))
            legacy ~= LegacyRow(row.peek!string(0), row.peek!string(1), row.peek!string(2),
                row.peek!string(3), row.peek!string(4), row.peek!string(5));
        foreach (ref lr; legacy)
        {
            auto scId = lr.cid.length ? lr.cid : ("conv-" ~ (lr.harness.length ? lr.harness : "general"));
            auto convTitle = lr.cid.length ? lr.cid : (harnessDisplayName(lr.harness) ~ " session");
            ensureSourceConversation(scId, lr.harness, convTitle);
            auto tId = "top-" ~ lr.id;
            auto tTitle = lr.subj.length ? lr.subj : "Follow-up";
            createTopicWithId(tId, scId, lr.harness, tTitle, "", lr.status);
            auto upd = db.prepare("UPDATE messages SET source_conversation_id = :sc, topic_id = :tid WHERE id = :id");
            upd.bind(":sc", scId);
            upd.bind(":tid", tId);
            upd.bind(":id", lr.id);
            upd.execute();
        }
    }

    void close() @trusted
    {
        db.close();
    }

    void seedHarnesses(const HarnessAddress[] list) @trusted
    {
        foreach (ref h; list)
            upsertHarness(h);
    }

    void upsertHarness(const ref HarnessAddress h) @trusted
    {
        auto stmt = db.prepare(`
            INSERT INTO harnesses(id, display_name, local_part, address, enabled)
            VALUES(:id, :dn, :lp, :addr, :en)
            ON CONFLICT(id) DO UPDATE SET
                display_name=excluded.display_name,
                local_part=excluded.local_part,
                address=excluded.address,
                enabled=excluded.enabled
        `);
        stmt.bind(":id", h.id);
        stmt.bind(":dn", h.displayName);
        stmt.bind(":lp", h.localPart);
        stmt.bind(":addr", h.address);
        stmt.bind(":en", h.enabled ? 1 : 0);
        stmt.execute();
    }

    HarnessAddress[] listHarnesses() @trusted
    {
        HarnessAddress[] outList;
        foreach (row; db.execute("SELECT id, display_name, local_part, address, enabled FROM harnesses ORDER BY id"))
        {
            outList ~= HarnessAddress(
                row.peek!string(0),
                row.peek!string(1),
                row.peek!string(2),
                row.peek!string(3),
                row.peek!int(4) != 0,
            );
        }
        return outList;
    }

    private static string nn(string s) @safe pure nothrow
    {
        return s.length ? s : "";
    }

    SourceConversation ensureSourceConversation(string id, string harness, string title = "") @trusted
    {
        SourceConversation existing;
        if (getSourceConversation(id, existing))
            return existing;
        auto p = personaForSeed(id);
        auto now = isoNowUtc();
        auto useTitle = title.length ? title : (harnessDisplayName(harness) ~ " conversation");
        auto stmt = db.prepare(`
            INSERT OR IGNORE INTO source_conversations(
                id, harness, title, persona_name, persona_archetype, persona_icon,
                persona_accent, persona_tagline, persona_tone_prompt, created_at, updated_at
            ) VALUES (:id, :h, :t, :pn, :pa, :pi, :pc, :pt, :ptp, :ca, :ua)
        `);
        stmt.bind(":id", nn(id));
        stmt.bind(":h", nn(harness));
        stmt.bind(":t", nn(useTitle));
        stmt.bind(":pn", p.name);
        stmt.bind(":pa", p.archetype);
        stmt.bind(":pi", p.iconKey);
        stmt.bind(":pc", p.accentHex);
        stmt.bind(":pt", p.tagline);
        stmt.bind(":ptp", p.tonePrompt);
        stmt.bind(":ca", now);
        stmt.bind(":ua", now);
        stmt.execute();
        getSourceConversation(id, existing);
        return existing;
    }

    bool getSourceConversation(string id, out SourceConversation sc) @trusted
    {
        auto stmt = db.prepare(`
            SELECT sc.id, sc.harness, sc.title, sc.persona_name, sc.persona_archetype,
                   sc.persona_icon, sc.persona_accent, sc.persona_tagline, sc.persona_tone_prompt,
                   (SELECT COUNT(*) FROM topics t WHERE t.source_conversation_id = sc.id AND t.merged_into_topic_id = ''),
                   (SELECT COUNT(*) FROM messages m WHERE m.source_conversation_id = sc.id AND m.status = 'needs_followup'),
                   sc.created_at, sc.updated_at
            FROM source_conversations sc WHERE sc.id = :id LIMIT 1
        `);
        stmt.bind(":id", id);
        auto res = stmt.execute();
        if (res.empty)
            return false;
        auto row = res.front;
        sc = SourceConversation(
            row.peek!string(0), row.peek!string(1), row.peek!string(2),
            row.peek!string(3), row.peek!string(4), row.peek!string(5),
            row.peek!string(6), row.peek!string(7), row.peek!string(8),
            row.peek!int(9), row.peek!int(10), row.peek!string(11), row.peek!string(12),
        );
        return true;
    }

    SourceConversation[] listSourceConversations() @trusted
    {
        SourceConversation[] list;
        auto stmt = db.prepare(`
            SELECT sc.id, sc.harness, sc.title, sc.persona_name, sc.persona_archetype,
                   sc.persona_icon, sc.persona_accent, sc.persona_tagline, sc.persona_tone_prompt,
                   (SELECT COUNT(*) FROM topics t WHERE t.source_conversation_id = sc.id AND t.merged_into_topic_id = ''),
                   (SELECT COUNT(*) FROM messages m WHERE m.source_conversation_id = sc.id AND m.status = 'needs_followup'),
                   sc.created_at, sc.updated_at
            FROM source_conversations sc ORDER BY sc.updated_at DESC
        `);
        foreach (row; stmt.execute())
        {
            list ~= SourceConversation(
                row.peek!string(0), row.peek!string(1), row.peek!string(2),
                row.peek!string(3), row.peek!string(4), row.peek!string(5),
                row.peek!string(6), row.peek!string(7), row.peek!string(8),
                row.peek!int(9), row.peek!int(10), row.peek!string(11), row.peek!string(12),
            );
        }
        return list;
    }

    void updatePersona(string convId, string name, string archetype, string icon,
        string accent, string tagline, string tonePrompt, string title = "") @trusted
    {
        auto stmt = db.prepare(`
            UPDATE source_conversations
            SET persona_name = :pn,
                persona_archetype = :pa,
                persona_icon = :pi,
                persona_accent = :pc,
                persona_tagline = :pt,
                persona_tone_prompt = :ptp,
                title = CASE WHEN :title != '' THEN :title ELSE title END,
                updated_at = :ua
            WHERE id = :id
        `);
        stmt.bind(":pn", nn(name));
        stmt.bind(":pa", nn(archetype));
        stmt.bind(":pi", nn(icon.length ? icon : "sparkles"));
        stmt.bind(":pc", nn(accent.length ? accent : "#E0249A"));
        stmt.bind(":pt", nn(tagline));
        stmt.bind(":ptp", nn(tonePrompt));
        stmt.bind(":title", nn(title));
        stmt.bind(":ua", isoNowUtc());
        stmt.bind(":id", convId);
        stmt.execute();
    }

    SourceConversation randomizePersona(string convId) @trusted
    {
        SourceConversation cur;
        if (!getSourceConversation(convId, cur))
            cur = ensureSourceConversation(convId, "agy");
        auto next = pickRandomPersona(cur.personaName);
        updatePersona(convId, next.name, next.archetype, next.iconKey, next.accentHex, next.tagline, next.tonePrompt);
        getSourceConversation(convId, cur);
        return cur;
    }

    private void createTopicWithId(string id, string sourceConvId, string harness, string title,
        string cardImagePath, string status) @trusted
    {
        auto vis = fallbackVisualForTopic(id);
        auto now = isoNowUtc();
        auto stmt = db.prepare(`
            INSERT OR IGNORE INTO topics(
                id, source_conversation_id, harness, title, card_image_path,
                fallback_icon, fallback_tint, status, merged_into_topic_id, created_at, updated_at
            ) VALUES (:id, :sc, :h, :t, :img, :fi, :ft, :st, '', :ca, :ua)
        `);
        stmt.bind(":id", nn(id));
        stmt.bind(":sc", nn(sourceConvId));
        stmt.bind(":h", nn(harness));
        stmt.bind(":t", nn(title.length ? title : "Untitled topic"));
        stmt.bind(":img", nn(cardImagePath));
        stmt.bind(":fi", vis.iconKey);
        stmt.bind(":ft", vis.tintHex);
        stmt.bind(":st", status.length ? status : MessageStatus.open);
        stmt.bind(":ca", now);
        stmt.bind(":ua", now);
        stmt.execute();
    }

    TopicThread createTopic(string sourceConvId, string harness, string title,
        string cardImagePath = "", string status = MessageStatus.open, string forcedId = "") @trusted
    {
        ensureSourceConversation(sourceConvId, harness);
        auto tid = forcedId.length ? forcedId : newMessageId("top");
        createTopicWithId(tid, sourceConvId, harness, title, cardImagePath, status);
        TopicThread outT;
        getTopic(tid, outT);
        return outT;
    }

    bool getTopic(string topicId, out TopicThread t) @trusted
    {
        auto stmt = db.prepare(`
            SELECT t.id, t.source_conversation_id, t.harness, t.title, t.card_image_path,
                   t.fallback_icon, t.fallback_tint, t.status, t.merged_into_topic_id,
                   COALESCE((SELECT m.summary FROM messages m WHERE m.topic_id = t.id ORDER BY m.created_at DESC LIMIT 1), ''),
                   (SELECT COUNT(*) FROM messages m WHERE m.topic_id = t.id),
                   (SELECT COUNT(*) FROM messages m WHERE m.topic_id = t.id AND m.report_id != ''),
                   t.created_at, t.updated_at
            FROM topics t WHERE t.id = :id LIMIT 1
        `);
        stmt.bind(":id", topicId);
        auto res = stmt.execute();
        if (res.empty)
            return false;
        auto row = res.front;
        t = TopicThread(
            row.peek!string(0), row.peek!string(1), row.peek!string(2), row.peek!string(3),
            row.peek!string(4), row.peek!string(5), row.peek!string(6), row.peek!string(7),
            row.peek!string(8), row.peek!string(9), row.peek!int(10), row.peek!int(11) > 0,
            row.peek!string(12), row.peek!string(13),
        );
        return true;
    }

    TopicThread[] listTopics(string sourceConvId = "", string statusFilter = "",
        string harnessFilter = "", string search = "") @trusted
    {
        string where = " WHERE t.merged_into_topic_id = ''";
        if (sourceConvId.length)
            where ~= " AND t.source_conversation_id = :sc";
        if (statusFilter.length)
            where ~= " AND EXISTS (SELECT 1 FROM messages m WHERE m.topic_id = t.id AND m.status = :st)";
        if (harnessFilter.length)
            where ~= " AND t.harness = :h";
        if (search.strip.length)
            where ~= " AND (lower(t.title) LIKE :q OR EXISTS (SELECT 1 FROM messages m WHERE m.topic_id = t.id AND (lower(m.subject) LIKE :q OR lower(m.summary) LIKE :q)))";

        auto stmt = db.prepare(`
            SELECT t.id, t.source_conversation_id, t.harness, t.title, t.card_image_path,
                   t.fallback_icon, t.fallback_tint, t.status, t.merged_into_topic_id,
                   COALESCE((SELECT m.summary FROM messages m WHERE m.topic_id = t.id ORDER BY m.created_at DESC LIMIT 1), ''),
                   (SELECT COUNT(*) FROM messages m WHERE m.topic_id = t.id),
                   (SELECT COUNT(*) FROM messages m WHERE m.topic_id = t.id AND m.report_id != ''),
                   t.created_at, t.updated_at
            FROM topics t` ~ where ~ " ORDER BY t.updated_at DESC LIMIT 100");
        if (sourceConvId.length) stmt.bind(":sc", sourceConvId);
        if (statusFilter.length) stmt.bind(":st", statusFilter);
        if (harnessFilter.length) stmt.bind(":h", harnessFilter);
        if (search.strip.length) stmt.bind(":q", "%" ~ search.strip.toLower ~ "%");

        TopicThread[] list;
        foreach (row; stmt.execute())
        {
            list ~= TopicThread(
                row.peek!string(0), row.peek!string(1), row.peek!string(2), row.peek!string(3),
                row.peek!string(4), row.peek!string(5), row.peek!string(6), row.peek!string(7),
                row.peek!string(8), row.peek!string(9), row.peek!int(10), row.peek!int(11) > 0,
                row.peek!string(12), row.peek!string(13),
            );
        }
        return list;
    }

    void renameTopic(string topicId, string newTitle) @trusted
    {
        auto stmt = db.prepare("UPDATE topics SET title = :t, updated_at = :ua WHERE id = :id");
        stmt.bind(":t", nn(newTitle.strip));
        stmt.bind(":ua", isoNowUtc());
        stmt.bind(":id", topicId);
        stmt.execute();
    }

    /// Merge `fromTopicId` into `intoTopicId`, preserving chronological message history and topic references.
    bool mergeTopics(string fromTopicId, string intoTopicId) @trusted
    {
        if (!fromTopicId.length || !intoTopicId.length || fromTopicId == intoTopicId)
            return false;
        TopicThread src, dst;
        if (!getTopic(fromTopicId, src) || !getTopic(intoTopicId, dst))
            return false;
        auto now = isoNowUtc();
        auto moveMsgs = db.prepare("UPDATE messages SET topic_id = :dst, source_conversation_id = :sc, updated_at = :ua WHERE topic_id = :src");
        moveMsgs.bind(":dst", intoTopicId);
        moveMsgs.bind(":sc", dst.sourceConversationId);
        moveMsgs.bind(":ua", now);
        moveMsgs.bind(":src", fromTopicId);
        moveMsgs.execute();

        auto moveRefs = db.prepare("UPDATE OR IGNORE topic_references SET topic_id = :dst WHERE topic_id = :src");
        moveRefs.bind(":dst", intoTopicId);
        moveRefs.bind(":src", fromTopicId);
        moveRefs.execute();

        auto markMerged = db.prepare("UPDATE topics SET merged_into_topic_id = :dst, status = 'archived', updated_at = :ua WHERE id = :src");
        markMerged.bind(":dst", intoTopicId);
        markMerged.bind(":ua", now);
        markMerged.bind(":src", fromTopicId);
        markMerged.execute();

        auto touchDst = db.prepare("UPDATE topics SET updated_at = :ua WHERE id = :dst");
        touchDst.bind(":ua", now);
        touchDst.bind(":dst", intoTopicId);
        touchDst.execute();
        return true;
    }

    void addTopicReferences(string messageId, const string[] topicIds) @trusted
    {
        foreach (tid; topicIds)
        {
            if (!tid.length) continue;
            auto stmt = db.prepare("INSERT OR IGNORE INTO topic_references(message_id, topic_id) VALUES (:mid, :tid)");
            stmt.bind(":mid", messageId);
            stmt.bind(":tid", tid);
            stmt.execute();
        }
    }

    string[] getTopicReferences(string messageId) @trusted
    {
        string[] list;
        auto stmt = db.prepare("SELECT topic_id FROM topic_references WHERE message_id = :mid");
        stmt.bind(":mid", messageId);
        foreach (row; stmt.execute())
            list ~= row.peek!string(0);
        return list;
    }

    void setActiveSelection(string sourceConvId, string topicId, string messageId) @trusted
    {
        auto now = isoNowUtc();
        void put(string k, string v)
        {
            auto s = db.prepare("INSERT OR REPLACE INTO ui_state(key, value, updated_at) VALUES (:k, :v, :ua)");
            s.bind(":k", k);
            s.bind(":v", nn(v));
            s.bind(":ua", now);
            s.execute();
        }
        put("active_conv", sourceConvId);
        put("active_topic", topicId);
        put("active_msg", messageId);
        put("active_updated", now);
    }

    ActiveSelection getActiveSelection() @trusted
    {
        ActiveSelection sel;
        foreach (row; db.execute("SELECT key, value FROM ui_state WHERE key IN ('active_conv','active_topic','active_msg','active_updated')"))
        {
            auto k = row.peek!string(0);
            auto v = row.peek!string(1);
            if (k == "active_conv") sel.sourceConversationId = v;
            else if (k == "active_topic") sel.topicId = v;
            else if (k == "active_msg") sel.messageId = v;
            else if (k == "active_updated") sel.updatedAt = v;
        }
        return sel;
    }

    void insertReport(string id, string title, string harness, string conversationId,
        string deeplink, string diskPath, string httpUrl) @trusted
    {
        auto stmt = db.prepare(`
            INSERT OR REPLACE INTO reports(id, title, harness, conversation_id, deeplink, disk_path, http_url, created_at)
            VALUES(:id, :title, :harness, :cid, :dl, :dp, :url, :ca)
        `);
        stmt.bind(":id", nn(id));
        stmt.bind(":title", nn(title));
        stmt.bind(":harness", nn(harness));
        stmt.bind(":cid", nn(conversationId));
        stmt.bind(":dl", nn(deeplink));
        stmt.bind(":dp", nn(diskPath));
        stmt.bind(":url", nn(httpUrl));
        stmt.bind(":ca", isoNowUtc());
        stmt.execute();
    }

    MailMessage insertMessage(MailMessage m, string topicTitle = "", string cardImagePath = "") @trusted
    {
        auto now = isoNowUtc();
        if (!m.id.length)
            m.id = newMessageId("msg");
        if (!m.createdAt.length)
            m.createdAt = now;
        m.updatedAt = now;
        if (m.needsFollowup && m.status == MessageStatus.open)
            m.status = MessageStatus.needsFollowup;
        if (!m.sourceConversationId.length)
            m.sourceConversationId = m.conversationId.length ? m.conversationId : ("conv-" ~ (m.harness.length ? m.harness : "general"));
        ensureSourceConversation(m.sourceConversationId, m.harness);
        if (!m.topicId.length)
        {
            auto t = createTopic(m.sourceConversationId, m.harness,
                topicTitle.length ? topicTitle : (m.subject.length ? m.subject : "Follow-up"),
                cardImagePath, m.status);
            m.topicId = t.id;
        }
        else
        {
            createTopicWithId(m.topicId, m.sourceConversationId, m.harness,
                topicTitle.length ? topicTitle : (m.subject.length ? m.subject : "Follow-up"),
                cardImagePath, m.status);
            auto touch = db.prepare("UPDATE topics SET updated_at = :ua, status = :st WHERE id = :tid");
            touch.bind(":ua", now);
            touch.bind(":st", m.status);
            touch.bind(":tid", m.topicId);
            touch.execute();
        }

        auto stmt = db.prepare(`
            INSERT INTO messages(
                id, conversation_id, source_conversation_id, topic_id, harness, sender_role, channel,
                from_addr, to_addr, subject, greeting, summary, body_text, body_markdown, signature,
                initiative_notes_json, deeplink, report_id, report_path, report_url, typst_pdf_path,
                status, needs_followup, invalidated_by, invalidated_reason, external_message_id,
                gmail_message_id, in_reply_to, reply_text, delivered_via_bus,
                activity_log_json, ending_boilerplate_json, file_chips_json, referenced_topics_json,
                created_at, updated_at
            ) VALUES (
                :id, :cid, :scid, :tid, :harness, :srole, :chan,
                :from, :to, :subj, :greet, :sum, :body, :bmd, :sig,
                :initj, :dl, :rid, :rpath, :rurl, :tpdf,
                :status, :nf, :ib, :ir, :extid,
                :gmid, :irt, :rep, :dvb,
                :actj, :endj, :fcj, :refj,
                :ca, :ua
            )
        `);
        stmt.bind(":id", nn(m.id));
        stmt.bind(":cid", nn(m.conversationId));
        stmt.bind(":scid", nn(m.sourceConversationId));
        stmt.bind(":tid", nn(m.topicId));
        stmt.bind(":harness", nn(m.harness));
        stmt.bind(":srole", nn(m.senderRole.length ? m.senderRole : "agent"));
        stmt.bind(":chan", nn(m.channel.length ? m.channel : "gent-mail"));
        stmt.bind(":from", nn(m.fromAddr));
        stmt.bind(":to", nn(m.toAddr));
        stmt.bind(":subj", nn(m.subject));
        stmt.bind(":greet", nn(m.greeting));
        stmt.bind(":sum", nn(m.summary));
        stmt.bind(":body", nn(m.bodyText));
        stmt.bind(":bmd", nn(m.bodyMarkdown));
        stmt.bind(":sig", nn(m.signature));
        stmt.bind(":initj", serializeStringList(m.initiativeNotes));
        stmt.bind(":dl", nn(m.deeplink));
        stmt.bind(":rid", nn(m.reportId));
        stmt.bind(":rpath", nn(m.reportPath));
        stmt.bind(":rurl", nn(m.reportUrl));
        stmt.bind(":tpdf", nn(m.typstPdfPath));
        stmt.bind(":status", nn(m.status));
        stmt.bind(":nf", m.needsFollowup ? 1 : 0);
        stmt.bind(":ib", nn(m.invalidatedBy));
        stmt.bind(":ir", nn(m.invalidatedReason));
        stmt.bind(":extid", nn(m.externalMessageId));
        stmt.bind(":gmid", nn(m.gmailMessageId));
        stmt.bind(":irt", nn(m.inReplyTo));
        stmt.bind(":rep", nn(m.replyText));
        stmt.bind(":dvb", m.deliveredViaBus ? 1 : 0);
        stmt.bind(":actj", serializeActivityLog(m.activityLog));
        stmt.bind(":endj", serializeBoilerplate(m.endingBoilerplate));
        stmt.bind(":fcj", serializeFileChips(m.fileChips));
        stmt.bind(":refj", serializeStringList(m.referencedTopicIds));
        stmt.bind(":ca", nn(m.createdAt));
        stmt.bind(":ua", nn(m.updatedAt));
        stmt.execute();
        if (m.referencedTopicIds.length)
            addTopicReferences(m.id, m.referencedTopicIds);
        return m;
    }

    private MailMessage readRow(Row row) @trusted
    {
        MailMessage m;
        m.id = row.peek!string(0);
        m.conversationId = row.peek!string(1);
        m.sourceConversationId = row.peek!string(2);
        m.topicId = row.peek!string(3);
        m.harness = row.peek!string(4);
        m.senderRole = row.peek!string(5);
        m.channel = row.peek!string(6);
        m.fromAddr = row.peek!string(7);
        m.toAddr = row.peek!string(8);
        m.subject = row.peek!string(9);
        m.greeting = row.peek!string(10);
        m.summary = row.peek!string(11);
        m.bodyText = row.peek!string(12);
        m.bodyMarkdown = row.peek!string(13);
        m.signature = row.peek!string(14);
        m.initiativeNotes = deserializeStringList(row.peek!string(15));
        m.deeplink = row.peek!string(16);
        m.reportId = row.peek!string(17);
        m.reportPath = row.peek!string(18);
        m.reportUrl = row.peek!string(19);
        m.typstPdfPath = row.peek!string(20);
        m.status = row.peek!string(21);
        m.needsFollowup = row.peek!int(22) != 0;
        m.invalidatedBy = row.peek!string(23);
        m.invalidatedReason = row.peek!string(24);
        m.externalMessageId = row.peek!string(25);
        m.gmailMessageId = row.peek!string(26);
        m.inReplyTo = row.peek!string(27);
        m.replyText = row.peek!string(28);
        m.deliveredViaBus = row.peek!int(29) != 0;
        m.activityLog = deserializeActivityLog(row.peek!string(30));
        m.endingBoilerplate = deserializeBoilerplate(row.peek!string(31));
        m.fileChips = deserializeFileChips(row.peek!string(32));
        m.referencedTopicIds = deserializeStringList(row.peek!string(33));
        m.createdAt = row.peek!string(34);
        m.updatedAt = row.peek!string(35);
        return m;
    }

    private enum string selectCols = `
        SELECT id, conversation_id, source_conversation_id, topic_id, harness, sender_role, channel,
               from_addr, to_addr, subject, greeting, summary, body_text, body_markdown, signature,
               initiative_notes_json, deeplink, report_id, report_path, report_url, typst_pdf_path,
               status, needs_followup, invalidated_by, invalidated_reason, external_message_id,
               gmail_message_id, in_reply_to, reply_text, delivered_via_bus,
               activity_log_json, ending_boilerplate_json, file_chips_json, referenced_topics_json,
               created_at, updated_at
        FROM messages
    `;

    bool getMessage(string id, out MailMessage msg) @trusted
    {
        auto stmt = db.prepare(selectCols ~ " WHERE id = :id LIMIT 1");
        stmt.bind(":id", id);
        auto res = stmt.execute();
        if (res.empty)
            return false;
        msg = readRow(res.front);
        return true;
    }

    MailMessage[] listTopicMessages(string topicId) @trusted
    {
        auto stmt = db.prepare(selectCols ~ " WHERE topic_id = :tid ORDER BY created_at ASC");
        stmt.bind(":tid", topicId);
        MailMessage[] list;
        foreach (row; stmt.execute())
            list ~= readRow(row);
        return list;
    }

    MailMessage[] listMessages(MailFilter filter = MailFilter.init) @trusted
    {
        string where = " WHERE 1=1";
        if (filter.status.length)
            where ~= " AND status = :status";
        else if (!filter.includeInvalidated)
            where ~= " AND status != 'invalidated'";
        if (filter.harness.length)
            where ~= " AND harness = :harness";
        if (filter.sourceConversationId.length)
            where ~= " AND source_conversation_id = :scid";
        if (filter.topicId.length)
            where ~= " AND topic_id = :tid";
        if (filter.onlyFollowups)
            where ~= " AND needs_followup = 1 AND status = 'needs_followup'";
        if (filter.search.strip.length)
            where ~= " AND (lower(subject) LIKE :q OR lower(summary) LIKE :q OR lower(conversation_id) LIKE :q OR lower(harness) LIKE :q)";

        auto lim = filter.limit > 0 ? filter.limit : 100;
        auto stmt = db.prepare(selectCols ~ where ~ " ORDER BY created_at DESC LIMIT :lim");
        if (filter.status.length)
            stmt.bind(":status", filter.status);
        if (filter.harness.length)
            stmt.bind(":harness", filter.harness);
        if (filter.sourceConversationId.length)
            stmt.bind(":scid", filter.sourceConversationId);
        if (filter.topicId.length)
            stmt.bind(":tid", filter.topicId);
        if (filter.search.strip.length)
            stmt.bind(":q", "%" ~ filter.search.strip.toLower ~ "%");
        stmt.bind(":lim", lim);

        MailMessage[] list;
        foreach (row; stmt.execute())
            list ~= readRow(row);
        return list;
    }

    void updateTypstPdfPath(string msgId, string pdfPath) @trusted
    {
        auto stmt = db.prepare("UPDATE messages SET typst_pdf_path = :p, updated_at = :ua WHERE id = :id");
        stmt.bind(":p", nn(pdfPath));
        stmt.bind(":ua", isoNowUtc());
        stmt.bind(":id", msgId);
        stmt.execute();
    }

    void updateGmailId(string msgId, string gmailMessageId, string externalMessageId = "") @trusted
    {
        auto stmt = db.prepare(`
            UPDATE messages
            SET gmail_message_id = :gmid,
                external_message_id = CASE WHEN :extid != '' THEN :extid ELSE external_message_id END,
                updated_at = :ua
            WHERE id = :id
        `);
        stmt.bind(":gmid", gmailMessageId);
        stmt.bind(":extid", externalMessageId);
        stmt.bind(":ua", isoNowUtc());
        stmt.bind(":id", msgId);
        stmt.execute();
    }

    void markRead(string id) @trusted
    {
        auto stmt = db.prepare(`
            UPDATE messages
            SET status = CASE WHEN status = 'needs_followup' THEN 'open' ELSE status END,
                updated_at = :ua
            WHERE id = :id
        `);
        stmt.bind(":ua", isoNowUtc());
        stmt.bind(":id", id);
        stmt.execute();
    }

    void archiveMessage(string id) @trusted
    {
        auto stmt = db.prepare("UPDATE messages SET status = 'archived', needs_followup = 0, updated_at = :ua WHERE id = :id");
        stmt.bind(":ua", isoNowUtc());
        stmt.bind(":id", id);
        stmt.execute();
    }

    void recordReply(string parentId, string replyText, bool deliveredViaBus) @trusted
    {
        auto stmt = db.prepare(`
            UPDATE messages
            SET status = 'replied',
                needs_followup = 0,
                reply_text = :rep,
                delivered_via_bus = :dvb,
                updated_at = :ua
            WHERE id = :id
        `);
        stmt.bind(":rep", replyText);
        stmt.bind(":dvb", deliveredViaBus ? 1 : 0);
        stmt.bind(":ua", isoNowUtc());
        stmt.bind(":id", parentId);
        stmt.execute();
    }

    MailMessage[] invalidateConversation(string conversationId, string reason, string byMsgId = "") @trusted
    {
        auto sel = db.prepare(selectCols ~ " WHERE (conversation_id = :cid OR source_conversation_id = :cid) AND status IN ('needs_followup','open')");
        sel.bind(":cid", conversationId);
        MailMessage[] affected;
        foreach (row; sel.execute())
            affected ~= readRow(row);

        if (affected.length)
        {
            auto upd = db.prepare(`
                UPDATE messages
                SET status = 'invalidated',
                    needs_followup = 0,
                    invalidated_by = :by,
                    invalidated_reason = :reason,
                    updated_at = :ua
                WHERE (conversation_id = :cid OR source_conversation_id = :cid) AND status IN ('needs_followup','open')
            `);
            upd.bind(":by", byMsgId);
            upd.bind(":reason", reason);
            upd.bind(":ua", isoNowUtc());
            upd.bind(":cid", conversationId);
            upd.execute();
        }
        return affected;
    }

    bool invalidateMessage(string id, string reason, out MailMessage affected, string byMsgId = "") @trusted
    {
        if (!getMessage(id, affected))
            return false;
        auto upd = db.prepare(`
            UPDATE messages
            SET status = 'invalidated',
                needs_followup = 0,
                invalidated_by = :by,
                invalidated_reason = :reason,
                updated_at = :ua
            WHERE id = :id
        `);
        upd.bind(":by", byMsgId);
        upd.bind(":reason", reason);
        upd.bind(":ua", isoNowUtc());
        upd.bind(":id", id);
        upd.execute();
        affected.status = MessageStatus.invalidated;
        affected.needsFollowup = false;
        affected.invalidatedBy = byMsgId;
        affected.invalidatedReason = reason;
        return true;
    }

    MailboxCounts counts() @trusted
    {
        MailboxCounts c;
        foreach (row; db.execute("SELECT status, COUNT(*) FROM messages GROUP BY status"))
        {
            auto st = row.peek!string(0);
            auto n = row.peek!int(1);
            c.total += n;
            switch (st)
            {
            case MessageStatus.needsFollowup: c.needsFollowup = n; break;
            case MessageStatus.open: c.open = n; break;
            case MessageStatus.replied: c.replied = n; break;
            case MessageStatus.invalidated: c.invalidated = n; break;
            case MessageStatus.archived: c.archived = n; break;
            default: break;
            }
        }
        foreach (row; db.execute("SELECT harness, COUNT(*) FROM messages WHERE status != 'invalidated' GROUP BY harness"))
            c.byHarness[row.peek!string(0)] = row.peek!int(1);
        foreach (row; db.execute("SELECT COUNT(*) FROM topics WHERE merged_into_topic_id = ''"))
            c.topicCount = row.peek!int(0);
        foreach (row; db.execute("SELECT COUNT(*) FROM source_conversations"))
            c.conversationCount = row.peek!int(0);
        return c;
    }
}

unittest
{
    auto store = new MailStore(":memory:");
    scope (exit) store.close();
    store.seedHarnesses(defaultHarnesses("example.com"));
    assert(store.listHarnesses().length == 9);

    MailMessage m1;
    m1.conversationId = "conv-1";
    m1.harness = "agy";
    m1.fromAddr = "antigravity@example.com";
    m1.toAddr = "user@example.com";
    m1.subject = "Review API";
    m1.greeting = "Hi Ryan,";
    m1.summary = "Ready for review";
    m1.signature = "- Mira";
    m1.activityLog = [ActivityLogItem("Checked schema", "step", "done", 4000)];
    m1.endingBoilerplate = [BoilerplateItem("check-mojibake passed", "pass")];
    m1.fileChips = [FileChip("docs/api.md", "api.md", "md", 12, 3)];
    m1.needsFollowup = true;
    m1 = store.insertMessage(m1, "API design");
    assert(m1.status == MessageStatus.needsFollowup);
    assert(m1.sourceConversationId == "conv-1" && m1.topicId.length);

    MailMessage m2;
    m2.conversationId = "conv-1";
    m2.harness = "agy";
    m2.subject = "API auth edge case";
    m2.summary = "One more note";
    m2.referencedTopicIds = [m1.topicId];
    m2 = store.insertMessage(m2, "API auth");

    auto topics = store.listTopics("conv-1");
    assert(topics.length == 2);
    assert(store.getTopicReferences(m2.id).length == 1);

    assert(store.mergeTopics(m2.topicId, m1.topicId));
    assert(store.listTopics("conv-1").length == 1);
    assert(store.listTopicMessages(m1.topicId).length == 2);

    auto origPersona = store.listSourceConversations()[0].personaName;
    auto randSc = store.randomizePersona("conv-1");
    assert(randSc.personaName != origPersona);

    store.setActiveSelection("conv-1", m1.topicId, m1.id);
    auto sel = store.getActiveSelection();
    assert(sel.messageId == m1.id && sel.topicId == m1.topicId);

    string sug;
    assert(detectTopicDrift("API design review", "On another note, can we check the installer icon path?", sug));
    assert(!detectTopicDrift("API design review", "Looks good!", sug));

    auto inv = store.invalidateConversation("conv-1", "Answered in chat");
    assert(inv.length == 2);
    auto c2 = store.counts();
    assert(c2.needsFollowup == 0 && c2.invalidated == 2);
}
