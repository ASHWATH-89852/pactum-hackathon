# Pactum — AI Commitment Intelligence & Hindsight Memory

Pactum is a multi-tenant commitment intelligence platform that tracks every customer promise, extracts commitments from authorized emails and meeting recordings, learns from historical outcomes with Hindsight Memory, warns employees before making risky promises, and drafts approval-gated customer follow-up emails.

## Core Capabilities

- **Authentication & Isolated Workspaces**: Company registration, login, PBKDF2-HMAC-SHA256 password hashing, HTTP-only session cookies & Bearer tokens, and strict `company_id` tenant isolation.
- **Authorized Email Integration**: Configure authorized addresses/domains, read/sync via IMAP or workspace inbox, and automatically extract promises, customers, owners, and deadlines.
- **Meeting Integration**: Upload transcripts (`.txt`, `.md`, `.vtt`, `.srt`, `.json`) and audio/video recordings (`.mp3`, `.wav`, `.m4a`, `.mp4`, `.webm`, `.ogg`) with speaker-attributed promise extraction.
- **Commitment Dashboard**: Track every promise, deadline, owner, status, and overdue commitment with interactive trend charts and filters.
- **Hindsight Memory & Customer Intelligence**: Record outcome lessons (`on_time`, `late`, `missed`), analyze reliability by category, customer, and owner, and surface struggle areas.
- **Pre-Promise Risk Warnings**: Score proposed promises (`0–99`) against historical failures, tight lead times, owner workload, and customer history before committing.
- **Ask Pactum AI**: Natural-language Q&A grounded in your company's commitments, emails, meetings, and hindsight patterns.
- **Approval-Gated Email Assistance**: Generate customer follow-up drafts and dispatch via SMTP (or workspace outbox) only after explicit human approval.

## Requirements

- macOS / Linux with Ruby 2.6+ and the `sqlite3` CLI (3.35+ with `-json` support). Ruby 3.0+ also needs the `webrick` gem; the Docker image installs it. No Node packages are required.

## Running Locally

```bash
./bin/server
```

Open `http://127.0.0.1:4567` in your browser and register a company workspace.

## Running Tests

```bash
ruby test/run_tests.rb
```
