# frozen_string_literal: true

require "json"
require "time"
require "date"
require "net/imap"
require "net/smtp"

module PromiseLedger
  class EmailAuthorizationError < StandardError; end

  class EmailService
    def initialize(db, extractor:, commitment_service:)
      @db = db
      @extractor = extractor
      @commitments = commitment_service
    end

    def list_emails(company_id:)
      @db.query(
        "SELECT * FROM emails WHERE company_id = :company_id ORDER BY received_at DESC, id DESC LIMIT 100",
        company_id: company_id
      )
    end

    def list_drafts(company_id:)
      @db.query(<<~SQL, company_id: company_id)
        SELECT d.*, c.promise AS commitment_promise, c.customer AS commitment_customer,
               c.deadline AS commitment_deadline, c.status AS commitment_status,
               u.name AS approved_by_name
        FROM email_drafts d
        LEFT JOIN commitments c ON c.id = d.commitment_id AND c.company_id = d.company_id
        LEFT JOIN users u ON u.id = d.approved_by
        WHERE d.company_id = :company_id
        ORDER BY CASE WHEN d.status = 'pending_approval' THEN 0 ELSE 1 END, d.id DESC
      SQL
    end

    def ingest_email(company_id:, sender:, recipients:, subject:, body:, received_at: nil, direction: "inbound", external_id: nil, enforce_authorization: true)
      sender = sender.to_s.strip
      recipients = recipients.to_s.strip
      subject = subject.to_s.strip
      body = body.to_s.strip
      raise ArgumentError, "Sender, subject, and body are required" if sender.empty? || subject.empty? || body.empty?

      is_authorized = authorized_for_company?(company_id, sender, recipients)
      if enforce_authorization && !is_authorized
        raise EmailAuthorizationError, "Email addresses (#{sender} -> #{recipients}) are not in this workspace's authorized email list. Authorize the sender or domain in Settings."
      end

      rec_at = normalize_timestamp(received_at)
      now = Time.now.utc.iso8601

      email_id = @db.insert(<<~SQL, company_id: company_id, external_id: external_id, direction: direction, sender: sender, recipients: recipients, subject: subject, body: body, received_at: rec_at, authorized: is_authorized ? 1 : 0, now: now)
        INSERT INTO emails (
          company_id, external_id, direction, sender, recipients, subject, body,
          received_at, authorized, processed, created_at
        ) VALUES (
          :company_id, :external_id, :direction, :sender, :recipients, :subject, :body,
          :received_at, :authorized, 0, :now
        )
      SQL

      extracted = []
      if is_authorized
        extracted = extract_and_store_from_email(company_id: company_id, email_id: email_id)
      end

      {
        email: @db.query_one("SELECT * FROM emails WHERE id = :id", id: email_id),
        extracted_commitments: extracted
      }
    end

    def sync_authorized_inbox(company_id:)
      settings = get_settings(company_id)
      if settings && settings["email_provider"] == "imap_smtp" && !settings["imap_host"].to_s.strip.empty?
        sync_via_imap(company_id, settings)
      else
        # Process any unprocessed authorized emails already in the workspace
        unprocessed = @db.query(
          "SELECT id FROM emails WHERE company_id = :company_id AND authorized = 1 AND processed = 0",
          company_id: company_id
        )
        extracted_all = []
        unprocessed.each do |row|
          extracted_all.concat(extract_and_store_from_email(company_id: company_id, email_id: row["id"]))
        end
        {
          mode: "sandbox_inbox",
          synced_emails: unprocessed.length,
          extracted_commitments: extracted_all
        }
      end
    end

    def generate_followup_draft(company_id:, commitment_id:, user_id:, purpose: "follow_up", tone: "professional", to_email: nil, custom_instructions: "", llm_client: nil)
      commitment = @commitments.find(company_id: company_id, id: commitment_id)
      raise ArgumentError, "Commitment not found in workspace" unless commitment

      company = @db.query_one("SELECT * FROM companies WHERE id = :id", id: company_id)
      user = @db.query_one("SELECT * FROM users WHERE id = :id AND company_id = :company_id", id: user_id, company_id: company_id)

      recipient_email = to_email.to_s.strip
      if recipient_email.empty?
        slug = commitment["customer"].downcase.gsub(/[^a-z0-9]+/, "")
        slug = "client" if slug.empty?
        recipient_email = "team@#{slug}.com"
      end

      effective_purpose = purpose.to_s.strip
      if effective_purpose.empty? || effective_purpose == "auto"
        effective_purpose = commitment["is_overdue"] ? "overdue_apology" : "status_update"
      end

      generated = nil
      if llm_client&.enabled?
        generated = generate_draft_via_llm(
          llm_client: llm_client,
          company: company,
          user: user,
          commitment: commitment,
          purpose: effective_purpose,
          tone: tone,
          custom_instructions: custom_instructions
        )
      end

      generated ||= generate_draft_builtin(
        company: company,
        user: user,
        commitment: commitment,
        purpose: effective_purpose,
        tone: tone,
        custom_instructions: custom_instructions
      )

      now = Time.now.utc.iso8601
      draft_id = @db.insert(<<~SQL, company_id: company_id, commitment_id: commitment_id, to_email: recipient_email, to_name: commitment["customer"], subject: generated[:subject], body: generated[:body], tone: tone.to_s, purpose: effective_purpose, user_id: user_id, now: now)
        INSERT INTO email_drafts (
          company_id, commitment_id, to_email, to_name, subject, body,
          tone, purpose, status, created_by, created_at, updated_at
        ) VALUES (
          :company_id, :commitment_id, :to_email, :to_name, :subject, :body,
          :tone, :purpose, 'pending_approval', :user_id, :now, :now
        )
      SQL

      @db.query_one(<<~SQL, id: draft_id)
        SELECT d.*, c.promise AS commitment_promise, c.customer AS commitment_customer,
               c.deadline AS commitment_deadline, c.status AS commitment_status
        FROM email_drafts d
        LEFT JOIN commitments c ON c.id = d.commitment_id
        WHERE d.id = :id
      SQL
    end

    def approve_and_send(company_id:, draft_id:, approver_user_id:, edited_subject: nil, edited_body: nil, edited_to_email: nil)
      draft = @db.query_one(
        "SELECT * FROM email_drafts WHERE id = :id AND company_id = :company_id",
        id: draft_id, company_id: company_id
      )
      raise ArgumentError, "Email draft not found in workspace" unless draft
      raise ArgumentError, "Draft has already been sent" if draft["status"] == "approved_sent"
      raise ArgumentError, "Rejected drafts cannot be sent" if draft["status"] == "rejected"

      subject = edited_subject && !edited_subject.strip.empty? ? edited_subject.strip : draft["subject"]
      body = edited_body && !edited_body.strip.empty? ? edited_body.strip : draft["body"]
      to_email = edited_to_email && !edited_to_email.strip.empty? ? edited_to_email.strip : draft["to_email"]

      approver = @db.query_one("SELECT * FROM users WHERE id = :id AND company_id = :company_id", id: approver_user_id, company_id: company_id)
      settings = get_settings(company_id)

      delivery_mode, delivery_log = deliver_email(
        settings: settings,
        from_email: approver&.dig("email") || settings&.dig("email_username") || "noreply@promiseledger.local",
        to_email: to_email,
        subject: subject,
        body: body
      )

      now = Time.now.utc.iso8601
      @db.transaction do |tx|
        tx.execute(<<~SQL, to_email: to_email, subject: subject, body: body, approver: approver_user_id, now: now, delivery_mode: delivery_mode, delivery_log: delivery_log, id: draft_id, company_id: company_id)
          UPDATE email_drafts
          SET to_email = :to_email, subject = :subject, body = :body,
              status = 'approved_sent', approved_by = :approver, approved_at = :now,
              sent_at = :now, delivery_mode = :delivery_mode, delivery_log = :delivery_log,
              updated_at = :now
          WHERE id = :id AND company_id = :company_id
        SQL

        tx.insert(<<~SQL, company_id: company_id, sender: approver&.dig("email") || "team@company.local", recipients: to_email, subject: subject, body: body, now: now)
          INSERT INTO emails (
            company_id, direction, sender, recipients, subject, body,
            received_at, authorized, processed, created_at
          ) VALUES (
            :company_id, 'outbound', :sender, :recipients, :subject, :body,
            :now, 1, 1, :now
          )
        SQL
      end

      @db.query_one(<<~SQL, id: draft_id)
        SELECT d.*, c.promise AS commitment_promise, c.customer AS commitment_customer,
               u.name AS approved_by_name
        FROM email_drafts d
        LEFT JOIN commitments c ON c.id = d.commitment_id
        LEFT JOIN users u ON u.id = d.approved_by
        WHERE d.id = :id
      SQL
    end

    def reject_draft(company_id:, draft_id:)
      draft = @db.query_one("SELECT * FROM email_drafts WHERE id = :id AND company_id = :company_id", id: draft_id, company_id: company_id)
      return nil unless draft
      raise ArgumentError, "Sent emails cannot be rejected" if draft["status"] == "approved_sent"

      now = Time.now.utc.iso8601
      @db.execute(
        "UPDATE email_drafts SET status = 'rejected', updated_at = :now WHERE id = :id AND company_id = :company_id",
        now: now, id: draft_id, company_id: company_id
      )
      @db.query_one("SELECT * FROM email_drafts WHERE id = :id", id: draft_id)
    end

    private

    def get_settings(company_id)
      @db.query_one("SELECT * FROM workspace_settings WHERE company_id = :company_id", company_id: company_id)
    end

    def authorized_for_company?(company_id, sender, recipients)
      settings = get_settings(company_id)
      return true unless settings

      patterns = JSON.parse(settings["authorized_addresses"] || "[]")
      return true if patterns.empty?

      emails = "#{sender}, #{recipients}".downcase.scan(/[a-z0-9._%+\-]+@[a-z0-9.\-]+\.[a-z]{2,}/)
      return false if emails.empty?

      patterns.any? do |pat|
        p_norm = pat.to_s.strip.downcase
        if p_norm.start_with?("*@")
          domain = p_norm[2..-1]
          emails.any? { |e| e.end_with?("@#{domain}") }
        else
          emails.include?(p_norm)
        end
      end
    rescue JSON::ParserError
      true
    end

    def extract_and_store_from_email(company_id:, email_id:)
      email = @db.query_one("SELECT * FROM emails WHERE id = :id AND company_id = :company_id", id: email_id, company_id: company_id)
      return [] unless email

      team_members = @db.query("SELECT id, name, email FROM users WHERE company_id = :company_id", company_id: company_id)
      items = @extractor.extract_from_email(
        subject: email["subject"],
        body: email["body"],
        sender: email["sender"],
        recipients: email["recipients"],
        received_at: email["received_at"],
        team_members: team_members
      )

      created = items.map do |item|
        res = @commitments.create(
          company_id: company_id,
          attrs: {
            "promise" => item[:promise],
            "customer" => item[:customer],
            "owner" => item[:owner],
            "deadline" => item[:deadline],
            "promised_at" => item[:promised_at],
            "category" => item[:category],
            "source_type" => "email",
            "source_id" => email_id,
            "evidence_quote" => item[:evidence_quote],
            "confidence" => item[:confidence]
          }
        )
        res[:commitment]
      end

      @db.execute("UPDATE emails SET processed = 1 WHERE id = :id", id: email_id)
      created
    end

    def sync_via_imap(company_id, settings)
      imap = Net::IMAP.new(settings["imap_host"], port: (settings["imap_port"] || 993).to_i, ssl: true)
      imap.login(settings["email_username"], settings["email_password"])
      imap.select("INBOX")
      uids = imap.search(["SINCE", (Date.today - 14).strftime("%d-%b-%Y")]).last(20)
      synced = 0
      extracted_all = []

      uids.each do |uid|
        msg = imap.fetch(uid, ["ENVELOPE", "BODY[TEXT]"]).first
        next unless msg

        env = msg.attr["ENVELOPE"]
        ext_id = "imap-#{uid}-#{env.message_id}"
        exists = @db.query_one("SELECT id FROM emails WHERE company_id = :cid AND external_id = :eid", cid: company_id, eid: ext_id)
        next if exists

        from_addr = env.from&.first ? "#{env.from.first.mailbox}@#{env.from.first.host}" : "unknown@unknown"
        to_addr = env.to&.map { |t| "#{t.mailbox}@#{t.host}" }&.join(", ") || settings["email_username"]
        next unless authorized_for_company?(company_id, from_addr, to_addr)

        res = ingest_email(
          company_id: company_id,
          sender: from_addr,
          recipients: to_addr,
          subject: env.subject.to_s,
          body: msg.attr["BODY[TEXT]"].to_s[0, 8000],
          received_at: env.date,
          external_id: ext_id
        )
        synced += 1
        extracted_all.concat(res[:extracted_commitments])
      end

      imap.logout
      imap.disconnect
      { mode: "imap_smtp", synced_emails: synced, extracted_commitments: extracted_all }
    rescue StandardError => e
      { mode: "imap_smtp", error: "IMAP sync failed: #{e.message}", synced_emails: 0, extracted_commitments: [] }
    end

    def deliver_email(settings:, from_email:, to_email:, subject:, body:)
      if settings && settings["email_provider"] == "imap_smtp" && !settings["smtp_host"].to_s.strip.empty?
        smtp = Net::SMTP.new(settings["smtp_host"], (settings["smtp_port"] || 587).to_i)
        smtp.enable_starttls_auto
        msg = <<~EMAIL
          From: #{from_email}
          To: #{to_email}
          Subject: #{subject}
          Date: #{Time.now.rfc2822}
          Content-Type: text/plain; charset=UTF-8

          #{body}
        EMAIL
        smtp.start("localhost", settings["email_username"], settings["email_password"], :plain) do |s|
          s.send_message(msg, from_email, to_email)
        end
        return ["smtp_live", "Sent via SMTP server #{settings['smtp_host']} at #{Time.now.utc.iso8601}"]
      end

      ["sandbox_outbox", "Approved and dispatched to workspace Outbox log (configure SMTP in Settings for live mail delivery)"]
    rescue StandardError => e
      ["smtp_failed_fallback", "SMTP attempt failed (#{e.message}); saved in Outbox log."]
    end

    def generate_draft_builtin(company:, user:, commitment:, purpose:, tone:, custom_instructions:)
      customer = commitment["customer"]
      promise = commitment["promise"]
      deadline = commitment["deadline"] || "our upcoming milestone"
      sender_name = user ? user["name"] : commitment["owner"]
      company_name = company ? company["name"] : "Our Team"
      warm = tone.to_s.downcase == "friendly"

      greeting = warm ? "Hi #{customer} team," : "Hello #{customer} team,"
      signoff = warm ? "Warm regards,\n#{sender_name}\n#{company_name}" : "Best regards,\n#{sender_name}\n#{company_name}"
      extra = custom_instructions.to_s.strip.empty? ? "" : "\n\nAdditional context: #{custom_instructions.strip}"

      case purpose
      when "overdue_apology"
        days_late = commitment["days_until_deadline"] ? commitment["days_until_deadline"].abs : 1
        new_eta = (Date.today + 3).iso8601
        subject = "Update & Revised Delivery Plan: #{promise[0, 55]}"
        body = <<~BODY.strip
          #{greeting}

          I wanted to follow up proactively regarding our commitment to #{promise}, which was originally targeted for #{deadline} (now #{days_late} day(s) past target).

          We take full ownership of the delay. #{commitment['owner']} is actively finalizing the remaining verification steps, and we have set a firm updated completion date of #{new_eta}. We will send you confirmation as soon as it is live.#{extra}

          Thank you for your patience, and please let me know if you'd like to hop on a quick call today.

          #{signoff}
        BODY
      when "deadline_extension"
        new_eta = commitment["deadline"] ? (Date.parse(commitment["deadline"]) + 5).iso8601 : (Date.today + 7).iso8601
        subject = "Timeline Adjustment Request: #{promise[0, 55]}"
        body = <<~BODY.strip
          #{greeting}

          Ahead of our #{deadline} target for #{promise}, I want to share an early timeline update so there are no surprises.

          To ensure full quality and reliability based on our engineering review, we recommend adjusting the delivery target to #{new_eta}. #{commitment['owner']} will share an interim progress milestone before then.#{extra}

          Please let us know if #{new_eta} works on your side or if we should prioritize a specific subset first.

          #{signoff}
        BODY
      when "delivery_confirmation"
        subject = "Completed: #{promise[0, 60]}"
        body = <<~BODY.strip
          #{greeting}

          Good news — we have completed our commitment to #{promise} ahead of/on our #{deadline} schedule.

          Please review and let #{commitment['owner']} know if everything meets your expectations or if any follow-up adjustments are needed.#{extra}

          #{signoff}
        BODY
      else
        subject = "Following Up: #{promise[0, 60]} (Target: #{deadline})"
        body = <<~BODY.strip
          #{greeting}

          I'm checking in on our commitment to #{promise}, currently scheduled for #{deadline} with #{commitment['owner']} leading delivery.

          Everything is on track, and we will follow up once final checks are wrapped up. Let us know if any requirements have changed on your end.#{extra}

          #{signoff}
        BODY
      end

      { subject: subject, body: body }
    end

    def generate_draft_via_llm(llm_client:, company:, user:, commitment:, purpose:, tone:, custom_instructions:)
      prompt = <<~PROMPT
        Company: #{company&.dig('name')}
        Sender: #{user&.dig('name')}
        Customer: #{commitment['customer']}
        Promise: #{commitment['promise']}
        Owner: #{commitment['owner']}
        Deadline: #{commitment['deadline'] || 'Not specified'}
        Current Status: #{commitment['effective_status']}
        Purpose: #{purpose}
        Tone: #{tone}
        Extra instructions: #{custom_instructions}
      PROMPT

      parsed = llm_client.complete_json(
        system_prompt: 'Write a concise, clear customer follow-up email. Return JSON {"subject": "...", "body": "..."}.',
        user_prompt: prompt
      )
      return nil unless parsed.is_a?(Hash) && parsed["subject"] && parsed["body"]

      { subject: parsed["subject"].to_s.strip, body: parsed["body"].to_s.strip }
    end

    def normalize_timestamp(ts)
      return Time.now.utc.iso8601 if ts.nil? || ts.to_s.strip.empty?

      Time.parse(ts.to_s).utc.iso8601
    rescue ArgumentError
      Time.now.utc.iso8601
    end
  end
end
