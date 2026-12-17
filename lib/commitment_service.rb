# frozen_string_literal: true

require "date"
require "time"

module PromiseLedger
  class CommitmentService
    def initialize(db, extractor:, hindsight:)
      @db = db
      @extractor = extractor
      @hindsight = hindsight
    end

    def list(company_id:, status: nil, owner: nil, customer: nil, overdue_only: false, search: nil)
      clauses = ["company_id = :company_id"]
      params = { company_id: company_id }

      if status && !status.strip.empty? && status != "all"
        if status == "overdue"
          clauses << "status IN ('pending', 'in_progress') AND deadline IS NOT NULL AND deadline < :today"
          params[:today] = Date.today.iso8601
        else
          clauses << "status = :status"
          params[:status] = status.strip
        end
      end

      if overdue_only
        clauses << "status IN ('pending', 'in_progress') AND deadline IS NOT NULL AND deadline < :today_ov"
        params[:today_ov] = Date.today.iso8601
      end

      if owner && !owner.strip.empty?
        clauses << "LOWER(owner) LIKE LOWER(:owner)"
        params[:owner] = "%#{owner.strip}%"
      end

      if customer && !customer.strip.empty?
        clauses << "LOWER(customer) LIKE LOWER(:customer)"
        params[:customer] = "%#{customer.strip}%"
      end

      if search && !search.strip.empty?
        clauses << "(LOWER(promise) LIKE LOWER(:search) OR LOWER(customer) LIKE LOWER(:search) OR LOWER(owner) LIKE LOWER(:search) OR LOWER(category) LIKE LOWER(:search))"
        params[:search] = "%#{search.strip}%"
      end

      rows = @db.query(<<~SQL, params)
        SELECT * FROM commitments
        WHERE #{clauses.join(' AND ')}
        ORDER BY
          CASE WHEN status IN ('pending', 'in_progress') AND deadline IS NOT NULL AND deadline < '#{Date.today.iso8601}' THEN 0 ELSE 1 END,
          CASE WHEN deadline IS NULL THEN 1 ELSE 0 END,
          deadline ASC,
          id DESC
      SQL

      rows.map { |r| decorate(r) }
    end

    def find(company_id:, id:)
      row = @db.query_one("SELECT * FROM commitments WHERE id = :id AND company_id = :company_id", id: id, company_id: company_id)
      row ? decorate(row) : nil
    end

    def create(company_id:, attrs:)
      promise = attrs["promise"].to_s.strip
      raise ArgumentError, "Promise description is required" if promise.empty?

      customer = attrs["customer"].to_s.strip
      customer = "Customer" if customer.empty?
      owner = attrs["owner"].to_s.strip
      owner = "Unassigned" if owner.empty?
      owner_email = attrs["owner_email"].to_s.strip
      promised_at = normalize_date(attrs["promised_at"]) || Date.today.iso8601
      deadline = normalize_date(attrs["deadline"])

      if deadline.nil? && attrs["deadline"] && !attrs["deadline"].to_s.strip.empty?
        deadline = @extractor.parse_deadline(attrs["deadline"].to_s, Date.parse(promised_at))
      end

      category = attrs["category"].to_s.strip
      category = @extractor.classify_category(promise) if category.empty?

      lead_time_days = if deadline
                         (Date.parse(deadline) - Date.parse(promised_at)).to_i
                       end

      risk = @hindsight.assess_risk(
        company_id: company_id,
        category: category,
        owner: owner,
        customer: customer,
        deadline: deadline,
        promised_at: promised_at,
        promise_text: promise
      )

      now = Time.now.utc.iso8601
      status = %w[pending in_progress fulfilled fulfilled_late missed cancelled].include?(attrs["status"].to_s) ? attrs["status"].to_s : "pending"

      id = @db.insert(<<~SQL, company_id: company_id, promise: promise, customer: customer, owner: owner, owner_email: owner_email, deadline: deadline, promised_at: promised_at, lead_time_days: lead_time_days, category: category, status: status, source_type: (attrs["source_type"] || "manual").to_s, source_id: attrs["source_id"], evidence_quote: attrs["evidence_quote"].to_s, confidence: (attrs["confidence"] || 0.9).to_f, risk_score: risk[:risk_score], risk_level: risk[:risk_level], risk_reason: risk[:warnings].join(" | "), notes: attrs["notes"].to_s, now: now)
        INSERT INTO commitments (
          company_id, promise, customer, owner, owner_email, deadline, promised_at,
          lead_time_days, category, status, source_type, source_id, evidence_quote,
          confidence, risk_score, risk_level, risk_reason, notes, created_at, updated_at
        ) VALUES (
          :company_id, :promise, :customer, :owner, :owner_email, :deadline, :promised_at,
          :lead_time_days, :category, :status, :source_type, :source_id, :evidence_quote,
          :confidence, :risk_score, :risk_level, :risk_reason, :notes, :now, :now
        )
      SQL

      if %w[fulfilled fulfilled_late missed].include?(status)
        @hindsight.record_outcome!(
          company_id: company_id,
          commitment_id: id,
          new_status: status,
          completed_at: attrs["fulfilled_at"] || Date.today.iso8601
        )
      end

      { commitment: find(company_id: company_id, id: id), risk_assessment: risk }
    end

    def update(company_id:, id:, attrs:)
      existing = @db.query_one("SELECT * FROM commitments WHERE id = :id AND company_id = :company_id", id: id, company_id: company_id)
      return nil unless existing

      new_status = attrs["status"]&.to_s
      if new_status && %w[fulfilled fulfilled_late missed].include?(new_status)
        @hindsight.record_outcome!(
          company_id: company_id,
          commitment_id: id,
          new_status: new_status,
          completed_at: attrs["fulfilled_at"] || Date.today.iso8601
        )
      end

      promise = attrs.key?("promise") ? attrs["promise"].to_s.strip : existing["promise"]
      customer = attrs.key?("customer") ? attrs["customer"].to_s.strip : existing["customer"]
      owner = attrs.key?("owner") ? attrs["owner"].to_s.strip : existing["owner"]
      deadline = attrs.key?("deadline") ? normalize_date(attrs["deadline"]) : existing["deadline"]
      category = attrs.key?("category") ? attrs["category"].to_s.strip : existing["category"]
      notes = attrs.key?("notes") ? attrs["notes"].to_s : existing["notes"]
      status_to_set = if new_status && !%w[fulfilled fulfilled_late missed].include?(new_status) && %w[pending in_progress cancelled].include?(new_status)
                        new_status
                      elsif !new_status
                        existing["status"]
                      else
                        @db.query_one("SELECT status FROM commitments WHERE id = :id", id: id)["status"]
                      end

      now = Time.now.utc.iso8601
      @db.execute(<<~SQL, promise: promise, customer: customer, owner: owner, deadline: deadline, category: category, notes: notes, status: status_to_set, now: now, id: id, company_id: company_id)
        UPDATE commitments
        SET promise = :promise, customer = :customer, owner = :owner, deadline = :deadline,
            category = :category, notes = :notes, status = :status, updated_at = :now
        WHERE id = :id AND company_id = :company_id
      SQL

      find(company_id: company_id, id: id)
    end

    def dashboard_stats(company_id:)
      all = list(company_id: company_id)
      today = Date.today
      soon_cutoff = (today + 3).iso8601
      today_str = today.iso8601

      active = all.select { |c| %w[pending in_progress].include?(c["status"]) }
      overdue = all.select { |c| c["is_overdue"] }
      due_soon = active.select { |c| c["deadline"] && c["deadline"] >= today_str && c["deadline"] <= soon_cutoff }
      completed = all.select { |c| %w[fulfilled fulfilled_late missed].include?(c["status"]) }
      on_time = completed.count { |c| c["status"] == "fulfilled" }
      high_risk = active.select { |c| %w[high critical].include?(c["risk_level"]) }

      {
        total: all.length,
        active: active.length,
        overdue: overdue.length,
        due_soon: due_soon.length,
        fulfilled: completed.count { |c| %w[fulfilled fulfilled_late].include?(c["status"]) },
        missed: completed.count { |c| c["status"] == "missed" },
        on_time_rate: completed.any? ? (on_time.to_f / completed.length * 100).round : 100,
        high_risk_active: high_risk.length
      }
    end

    private

    def decorate(row)
      today = Date.today.iso8601
      active = %w[pending in_progress].include?(row["status"])
      is_overdue = active && !row["deadline"].nil? && !row["deadline"].empty? && row["deadline"] < today
      days_until = if row["deadline"] && !row["deadline"].empty?
                     (Date.parse(row["deadline"]) - Date.today).to_i rescue nil
                   end

      row.merge(
        "is_overdue" => is_overdue,
        "days_until_deadline" => days_until,
        "effective_status" => is_overdue ? "overdue" : row["status"]
      )
    end

    def normalize_date(val)
      return nil if val.nil? || val.to_s.strip.empty?

      Date.parse(val.to_s).iso8601
    rescue ArgumentError
      nil
    end
  end
end
