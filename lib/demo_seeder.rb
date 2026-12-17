# frozen_string_literal: true

require "date"

module PromiseLedger
  class DemoSeeder
    def initialize(db:, commitment_service:, email_service:, meeting_service:, hindsight:)
      @db = db
      @commitments = commitment_service
      @emails = email_service
      @meetings = meeting_service
      @hindsight = hindsight
    end

    def seed_company!(company_id:, user_id:, owner_name:, owner_email:)
      today = Date.today

      # Historical completed/missed items to populate rich Hindsight Memory
      historical = [
        {
          "promise" => "Deliver custom Salesforce bidirectional sync",
          "customer" => "Northstar Logistics",
          "owner" => owner_name,
          "promised_at" => (today - 35).iso8601,
          "deadline" => (today - 30).iso8601,
          "category" => "custom_integration",
          "status" => "fulfilled_late",
          "fulfilled_at" => (today - 22).iso8601
        },
        {
          "promise" => "Complete NetSuite ERP webhook connector",
          "customer" => "Vanguard Retail",
          "owner" => "Marcus Vance",
          "promised_at" => (today - 25).iso8601,
          "deadline" => (today - 21).iso8601,
          "category" => "custom_integration",
          "status" => "missed",
          "fulfilled_at" => (today - 18).iso8601
        },
        {
          "promise" => "Provide SOC 2 Type II penetration test evidence",
          "customer" => "Meridian Bank",
          "owner" => "Priya Nair",
          "promised_at" => (today - 22).iso8601,
          "deadline" => (today - 15).iso8601,
          "category" => "security_audit",
          "status" => "fulfilled_late",
          "fulfilled_at" => (today - 9).iso8601
        },
        {
          "promise" => "Run executive QBR analytics walkthrough",
          "customer" => "Orbital Health",
          "owner" => owner_name,
          "promised_at" => (today - 10).iso8601,
          "deadline" => (today - 6).iso8601,
          "category" => "onboarding",
          "status" => "fulfilled",
          "fulfilled_at" => (today - 6).iso8601
        }
      ]

      historical.each do |attrs|
        @commitments.create(company_id: company_id, attrs: attrs)
      end

      # Active + Overdue items
      overdue_res = @commitments.create(
        company_id: company_id,
        attrs: {
          "promise" => "Deliver custom Workday HRIS SCIM integration",
          "customer" => "Acme Corp",
          "owner" => owner_name,
          "promised_at" => (today - 6).iso8601,
          "deadline" => (today - 2).iso8601,
          "category" => "custom_integration",
          "status" => "in_progress",
          "source_type" => "manual",
          "evidence_quote" => "Committed during renewal kickoff call"
        }
      )

      @commitments.create(
        company_id: company_id,
        attrs: {
          "promise" => "Send updated enterprise volume discount quote",
          "customer" => "Orbital Health",
          "owner" => "Priya Nair",
          "promised_at" => (today - 1).iso8601,
          "deadline" => (today + 2).iso8601,
          "category" => "pricing_discount",
          "status" => "pending",
          "source_type" => "manual"
        }
      )

      # Authorized Email Integration demo
      @emails.ingest_email(
        company_id: company_id,
        sender: owner_email,
        recipients: "cto@globex.io",
        subject: "Re: Globex Q4 Security Review",
        body: "Hi Elena,\n\nThanks for sending over the vendor checklist. I will send the completed ISO 27001 security audit questionnaire for Globex by #{(today + 3).iso8601}.\n\nBest,\n#{owner_name}",
        received_at: (today - 1).iso8601,
        direction: "outbound",
        enforce_authorization: false
      )

      # Meeting Integration demo
      @meetings.ingest_meeting(
        company_id: company_id,
        user_id: user_id,
        title: "Acme Corp Weekly Sync",
        meeting_date: today.iso8601,
        participants: [owner_name, "Marcus Vance", "Dana (Acme Corp)"],
        transcript: <<~TRANSCRIPT
          Dana (Acme Corp): Our finance team still sees timeouts on large invoice exports.
          Marcus Vance: I'll fix the invoice export timeout bug for Acme Corp by #{(today + 2).iso8601}.
        TRANSCRIPT
      )

      # Generate 1 pending-approval follow-up email draft for the overdue item
      if overdue_res[:commitment]
        @emails.generate_followup_draft(
          company_id: company_id,
          commitment_id: overdue_res[:commitment]["id"],
          user_id: user_id,
          purpose: "overdue_apology",
          tone: "professional",
          to_email: "ops@acmecorp.com"
        )
      end

      true
    end
  end
end
