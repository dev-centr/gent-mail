# Gent Mail

Local agent follow-up inbox, standalone HTML report server, and per-harness email bridge built with D, `dui`/`dew`, `d2sqlite3`, `prohelp`, and `dev-centr/agent-bus`.

## What it does

- **Short follow-ups with deeplinks:** agents send tweet-like summaries (`gent-mail send --needs-followup`) so you know what needs attention tomorrow without re-reading long chats.
- **Automatic invalidation:** when a later turn resolves or cancels a follow-up, `gent-mail invalidate --conversation <id> --delete-email` marks it invalidated and can trash the mirrored email.
- **HTML reports beside the inbox:** detailed plans, audits, and tables compile into self-contained shadcn/ui / solid-ui HTML5 reports with light/dark theme toggle, served from `http://127.0.0.1:47821/reports/<id>.html`.
- **Replies routed via `agent-bus`:** replying in Gent Mail formats an RFC-5322 envelope and passes it to `agent-bus deliver-email` with an explicit email-format disclosure header.
- **Per-harness DNS setup wizard:** generates MX, SPF, DMARC, and explicit literal forwarding rules (never enabling a catch-all) for each harness address on your own domain.

## Quick start

```shell
gent-mail status --json
gent-mail dns plan --json
gent-mail send --harness agy --subject "Review needed" --summary "Check API diff before merge" --needs-followup --no-email
gent-mail serve --listen 127.0.0.1:47821
gent-mail gui
```

## Build & test

```shell
dub test -c unittest --compiler=ldc2
dub build -c windowed --compiler=ldc2 --build=release
./gent-mail --self-test
```

## Environment variables

Secrets are never written to `config.kdl`.

- `CLOUDFLARE_API_TOKEN` — API token with Zone DNS / Email Routing / Email Sending permissions.
- `CLOUDFLARE_ACCOUNT_ID` — optional override when not set in `config.kdl`.
- `GENT_MAIL_SMTP_PASSWORD` — reserved for custom SMTP relay helpers.

## License

MIT — see [LICENSE](LICENSE).
