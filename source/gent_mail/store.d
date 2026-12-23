module gent_mail.store;

import d2sqlite3 : Database, Row;
import std.conv : to;
import std.datetime.systime : Clock;
import std.file : exists, mkdirRecurse;
import std.path : buildPath, dirName;
import std.random : uniform;
import std.format : format;
import std.string : strip, toLower;

import gent_mail.model;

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
        `);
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

    MailMessage insertMessage(MailMessage m) @trusted
    {
        auto now = isoNowUtc();
        if (!m.id.length)
            m.id = newMessageId("msg");
        if (!m.createdAt.length)
            m.createdAt = now;
        m.updatedAt = now;
        if (m.needsFollowup && m.status == MessageStatus.open)
            m.status = MessageStatus.needsFollowup;

        auto stmt = db.prepare(`
            INSERT INTO messages(
                id, conversation_id, harness, from_addr, to_addr, subject, summary, body_text,
                deeplink, report_id, report_path, report_url, status, needs_followup,
                invalidated_by, invalidated_reason, external_message_id, gmail_message_id,
                in_reply_to, reply_text, delivered_via_bus, created_at, updated_at
            ) VALUES (
                :id, :cid, :harness, :from, :to, :subj, :sum, :body,
                :dl, :rid, :rpath, :rurl, :status, :nf,
                :ib, :ir, :extid, :gmid,
                :irt, :rep, :dvb, :ca, :ua
            )
        `);
        stmt.bind(":id", nn(m.id));
        stmt.bind(":cid", nn(m.conversationId));
        stmt.bind(":harness", nn(m.harness));
        stmt.bind(":from", nn(m.fromAddr));
        stmt.bind(":to", nn(m.toAddr));
        stmt.bind(":subj", nn(m.subject));
        stmt.bind(":sum", nn(m.summary));
        stmt.bind(":body", nn(m.bodyText));
        stmt.bind(":dl", nn(m.deeplink));
        stmt.bind(":rid", nn(m.reportId));
        stmt.bind(":rpath", nn(m.reportPath));
        stmt.bind(":rurl", nn(m.reportUrl));
        stmt.bind(":status", nn(m.status));
        stmt.bind(":nf", m.needsFollowup ? 1 : 0);
        stmt.bind(":ib", nn(m.invalidatedBy));
        stmt.bind(":ir", nn(m.invalidatedReason));
        stmt.bind(":extid", nn(m.externalMessageId));
        stmt.bind(":gmid", nn(m.gmailMessageId));
        stmt.bind(":irt", nn(m.inReplyTo));
        stmt.bind(":rep", nn(m.replyText));
        stmt.bind(":dvb", m.deliveredViaBus ? 1 : 0);
        stmt.bind(":ca", nn(m.createdAt));
        stmt.bind(":ua", nn(m.updatedAt));
        stmt.execute();
        return m;
    }

    private MailMessage readRow(Row row) @trusted
    {
        MailMessage m;
        m.id = row.peek!string(0);
        m.conversationId = row.peek!string(1);
        m.harness = row.peek!string(2);
        m.fromAddr = row.peek!string(3);
        m.toAddr = row.peek!string(4);
        m.subject = row.peek!string(5);
        m.summary = row.peek!string(6);
        m.bodyText = row.peek!string(7);
        m.deeplink = row.peek!string(8);
        m.reportId = row.peek!string(9);
        m.reportPath = row.peek!string(10);
        m.reportUrl = row.peek!string(11);
        m.status = row.peek!string(12);
        m.needsFollowup = row.peek!int(13) != 0;
        m.invalidatedBy = row.peek!string(14);
        m.invalidatedReason = row.peek!string(15);
        m.externalMessageId = row.peek!string(16);
        m.gmailMessageId = row.peek!string(17);
        m.inReplyTo = row.peek!string(18);
        m.replyText = row.peek!string(19);
        m.deliveredViaBus = row.peek!int(20) != 0;
        m.createdAt = row.peek!string(21);
        m.updatedAt = row.peek!string(22);
        return m;
    }

    private enum string selectCols = `
        SELECT id, conversation_id, harness, from_addr, to_addr, subject, summary, body_text,
               deeplink, report_id, report_path, report_url, status, needs_followup,
               invalidated_by, invalidated_reason, external_message_id, gmail_message_id,
               in_reply_to, reply_text, delivered_via_bus, created_at, updated_at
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

    MailMessage[] listMessages(MailFilter filter = MailFilter.init) @trusted
    {
        string where = " WHERE 1=1";
        if (filter.status.length)
            where ~= " AND status = :status";
        else if (!filter.includeInvalidated)
            where ~= " AND status != 'invalidated'";
        if (filter.harness.length)
            where ~= " AND harness = :harness";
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
        if (filter.search.strip.length)
            stmt.bind(":q", "%" ~ filter.search.strip.toLower ~ "%");
        stmt.bind(":lim", lim);

        MailMessage[] list;
        foreach (row; stmt.execute())
            list ~= readRow(row);
        return list;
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
        auto sel = db.prepare(selectCols ~ " WHERE conversation_id = :cid AND status IN ('needs_followup','open')");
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
                WHERE conversation_id = :cid AND status IN ('needs_followup','open')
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
        return c;
    }
}

unittest
{
    auto store = new MailStore(":memory:");
    scope (exit) store.close();
    store.seedHarnesses(defaultHarnesses("example.com"));
    assert(store.listHarnesses().length == 8);

    MailMessage m;
    m.conversationId = "conv-1";
    m.harness = "agy";
    m.fromAddr = "antigravity@example.com";
    m.toAddr = "user@example.com";
    m.subject = "Review API";
    m.summary = "Ready for review";
    m.needsFollowup = true;
    m = store.insertMessage(m);
    assert(m.status == MessageStatus.needsFollowup);

    auto c = store.counts();
    assert(c.total == 1 && c.needsFollowup == 1);

    auto inv = store.invalidateConversation("conv-1", "Answered in chat");
    assert(inv.length == 1);
    auto c2 = store.counts();
    assert(c2.needsFollowup == 0 && c2.invalidated == 1);
}
