# frozen_string_literal: true

require "date"
require "time"

module PromiseLedger
  class HindsightEngine
    def initialize(db)
      @db = db
    end

    def record_outcome!(company_id:, commitment_id:, new_status:, completed_at: Date.today.iso8601)
      commitment = @db.query_one(
        "SELECT * FROM commitments WHERE id = :id AND company_id = :company_id",
        id: commitment_id, company_id: company_id
      )
      return nil unless commitment

      return nil unless %w[fulfilled fulfilled_late missed].include?(new_status)

      deadline = parse_date(commitment["deadline"])
      done_date = parse_date(completed_at) || Date.today
      promised_date = parse_date(commitment["promised_at"]) || done_date
      lead_time = deadline ? (deadline - promised_date).to_i : commitment["lead_time_days"]

      days_delta = if deadline
                     (done_date - deadline).to_i
                   else
                     new_status == "missed" ? 7 : 0
                   end

      effective_status = new_status
      if new_status == "fulfilled" && deadline && days_delta > 0
        effective_status = "fulfilled_late"
      end

      outcome = case effective_status
                when "fulfilled" then "on_time"
                when "fulfilled_late" then "late"
                else "missed"
                end

      lesson = build_lesson(commitment, outcome: outcome, days_delta: days_delta, lead_time: lead_time)
      now = Time.now.utc.iso8601

      @db.transaction do |tx|
        tx.execute(
          "UPDATE commitments SET status = :status, fulfilled_at = :fulfilled_at, days_delta = :days_delta, lead_time_days = :lead_time, updated_at = :now WHERE id = :id AND company_id = :company_id",
          status: effective_status,
          fulfilled_at: done_date.iso8601,
          days_delta: days_delta,
          lead_time: lead_time,
          now: now,
          id: commitment_id,
          company_id: company_id
        )

        # Replace any prior outcome memory for this commitment so re-marking stays clean
        tx.execute(
          "DELETE FROM hindsight_memories WHERE company_id = :company_id AND commitment_id = :commitment_id AND memory_type = 'outcome'",
          company_id: company_id, commitment_id: commitment_id
        )

        tx.insert(<<~SQL, company_id: company_id, commitment_id: commitment_id, category: commitment["category"], customer: commitment["customer"], owner: commitment["owner"], outcome: outcome, days_delta: days_delta, lead_time: lead_time, lesson: lesson, created_at: now)
          INSERT INTO hindsight_memories (
            company_id, commitment_id, memory_type, category, customer, owner,
            outcome, days_delta, lead_time_days, lesson, created_at
          ) VALUES (
            :company_id, :commitment_id, 'outcome', :category, :customer, :owner,
            :outcome, :days_delta, :lead_time, :lesson, :created_at
          )
        SQL
      end

      @db.query_one("SELECT * FROM commitments WHERE id = :id", id: commitment_id)
    end

    def assess_risk(company_id:, category:, owner: nil, customer: nil, deadline: nil, promised_at: Date.today.iso8601, promise_text: "")
      score = 10
      warnings = []
      evidence = []

      cat = (category.to_s.strip.empty? ? "general" : category.to_s.strip)
      ref_promised = parse_date(promised_at) || Date.today
      target_deadline = parse_date(deadline)
      lead_days = target_deadline ? (target_deadline - ref_promised).to_i : nil

      # 1. Historical performance for this category
      cat_rows = @db.query(<<~SQL, company_id: company_id, category: cat)
        SELECT id, promise, customer, owner, deadline, promised_at, lead_time_days, status, days_delta
        FROM commitments
        WHERE company_id = :company_id AND category = :category
          AND status IN ('fulfilled', 'fulfilled_late', 'missed')
      SQL

      # Include currently overdue active commitments in category as struggle signals
      cat_overdue = @db.query(<<~SQL, company_id: company_id, category: cat, today: Date.today.iso8601)
        SELECT id, promise, customer, deadline
        FROM commitments
        WHERE company_id = :company_id AND category = :category
          AND status IN ('pending', 'in_progress') AND deadline IS NOT NULL AND deadline < :today
      SQL

      total_cat = cat_rows.length + cat_overdue.length
      if total_cat > 0
        struggled = cat_rows.select { |r| %w[fulfilled_late missed].include?(r["status"]) }
        missed_cnt = cat_rows.count { |r| r["status"] == "missed" }
        late_cnt = cat_rows.count { |r| r["status"] == "fulfilled_late" }
        struggled_total = struggled.length + cat_overdue.length
        failure_rate = (struggled_total.to_f / total_cat * 100).round

        if failure_rate >= 50
          pts = failure_rate >= 75 ? 40 : 28
          score += pts
          avg_late = average_positive_delta(struggled)
          avg_text = avg_late > 0 ? " (averaging +#{avg_late} days late)" : ""
          warnings << "Historical struggle in '#{humanize_category(cat)}': #{struggled_total} of #{total_cat} past/active commitments (#{failure_rate}%) missed, slipped, or went overdue#{avg_text}."
          evidence.concat(struggled.first(3).map { |r| format_evidence(r) })
          evidence.concat(cat_overdue.first(2).map { |r| "Currently overdue: \"#{r['promise']}\" for #{r['customer']} (due #{r['deadline']})" })
        elsif failure_rate >= 25
          score += 14
          warnings << "Moderate friction in '#{humanize_category(cat)}': #{struggled_total} of #{total_cat} commitments had delays or misses (#{missed_cnt} missed, #{late_cnt} late)."
        end
      end

      # 2. Lead-time tightness vs historical delivery
      if lead_days
        if lead_days < 0
          score += 35
          warnings << "Deadline (#{target_deadline}) is already in the past."
        else
          # Check historical outcomes with tight lead times (<= 3 days)
          tight_rows = @db.query(<<~SQL, company_id: company_id)
            SELECT id, promise, category, status, lead_time_days, days_delta
            FROM commitments
            WHERE company_id = :company_id
              AND status IN ('fulfilled', 'fulfilled_late', 'missed')
              AND lead_time_days IS NOT NULL AND lead_time_days <= 3
          SQL
          if lead_days <= 3 && tight_rows.length >= 2
            tight_fail = tight_rows.count { |r| r["status"] != "fulfilled" }
            tight_rate = (tight_fail.to_f / tight_rows.length * 100).round
            if tight_rate >= 50
              score += 22
              warnings << "Tight turnaround warning: #{lead_days}-day deadline requested, and #{tight_fail} of #{tight_rows.length} past <=3-day promises failed on-time delivery (#{tight_rate}% slip rate)."
            end
          elsif lead_days <= 2
            score += 12
            warnings << "Short lead time (#{lead_days} days) leaves minimal buffer for reviews or unexpected blockers."
          end

          # Compare against average actual turnaround in same category
          completed_cat = cat_rows.select { |r| r["lead_time_days"] && r["status"] != "missed" }
          if completed_cat.any?
            actual_durations = completed_cat.map { |r| [r["lead_time_days"].to_i + [r["days_delta"].to_i, 0].max, 1].max }
            avg_actual = (actual_durations.sum.to_f / actual_durations.length).round(1)
            if lead_days < avg_actual * 0.7
              score += 15
              warnings << "Compressed timeline: proposed #{lead_days} days vs historical actual turnaround of #{avg_actual} days for '#{humanize_category(cat)}'."
            end
          end
        end
      end

      # 3. Owner workload and reliability
      owner_clean = owner.to_s.strip
      if !owner_clean.empty? && owner_clean != "Unassigned"
        owner_open = @db.query(<<~SQL, company_id: company_id, owner: owner_clean, today: Date.today.iso8601)
          SELECT id, promise, deadline
          FROM commitments
          WHERE company_id = :company_id AND LOWER(owner) = LOWER(:owner)
            AND status IN ('pending', 'in_progress')
        SQL
        owner_overdue = owner_open.select { |r| r["deadline"] && r["deadline"] < Date.today.iso8601 }

        if owner_overdue.length >= 2
          score += 18
          warnings << "Owner capacity risk: #{owner_clean} currently has #{owner_overdue.length} overdue and #{owner_open.length} total open commitments."
        elsif owner_open.length >= 5
          score += 10
          warnings << "High workload: #{owner_clean} already owns #{owner_open.length} open commitments."
        end

        owner_hist = @db.query(<<~SQL, company_id: company_id, owner: owner_clean)
          SELECT status FROM commitments
          WHERE company_id = :company_id AND LOWER(owner) = LOWER(:owner)
            AND status IN ('fulfilled', 'fulfilled_late', 'missed')
        SQL
        if owner_hist.length >= 3
          owner_misses = owner_hist.count { |r| r["status"] != "fulfilled" }
          if owner_misses.to_f / owner_hist.length >= 0.5
            score += 12
            warnings << "Owner history: #{owner_clean} slipped or missed #{owner_misses} of #{owner_hist.length} past commitments."
          end
        end
      end

      # 4. Customer history & existing open escalations
      cust_clean = customer.to_s.strip
      if !cust_clean.empty? && !%w[Customer External\ Customer Meeting\ Customer].include?(cust_clean)
        cust_issues = @db.query(<<~SQL, company_id: company_id, customer: cust_clean, today: Date.today.iso8601)
          SELECT id, promise, status, deadline
          FROM commitments
          WHERE company_id = :company_id AND LOWER(customer) = LOWER(:customer)
            AND (status IN ('fulfilled_late', 'missed') OR (status IN ('pending', 'in_progress') AND deadline IS NOT NULL AND deadline < :today))
        SQL
        if cust_issues.any?
          score += [cust_issues.length * 7, 18].min
          warnings << "Sensitive account: #{cust_clean} already experienced #{cust_issues.length} late, missed, or currently overdue commitment(s)."
        end
      end

      # 5. Keyword similarity against past hindsight failures
      keywords = extract_keywords(promise_text)
      if keywords.any?
        failed_memories = @db.query(<<~SQL, company_id: company_id)
          SELECT hm.*, c.promise
          FROM hindsight_memories hm
          LEFT JOIN commitments c ON c.id = hm.commitment_id
          WHERE hm.company_id = :company_id AND hm.outcome IN ('late', 'missed')
          ORDER BY hm.id DESC LIMIT 40
        SQL
        matched = failed_memories.select do |m|
          hay = "#{m['lesson']} #{m['promise']}".downcase
          keywords.count { |kw| hay.include?(kw) } >= 2
        end
        if matched.any?
          score += 12
          warnings << "Similar promise pattern detected in Hindsight Memory (#{matched.length} related past slip/miss)."
          evidence.concat(matched.first(2).map { |m| m["lesson"] })
        end
      end

      score = [[score, 5].max, 99].min
      level = if score >= 75
                "critical"
              elsif score >= 50
                "high"
              elsif score >= 30
                "medium"
              else
                "low"
              end

      recommendation = build_recommendation(
        level: level,
        category: cat,
        lead_days: lead_days,
        target_deadline: target_deadline,
        ref_promised: ref_promised,
        cat_rows: cat_rows
      )

      {
        risk_score: score,
        risk_level: level,
        should_warn: score >= 35,
        warnings: warnings.uniq,
        evidence: evidence.uniq.first(5),
        recommendation: recommendation
      }
    end

    def summarize_patterns(company_id)
      all = @db.query("SELECT * FROM commitments WHERE company_id = :company_id", company_id: company_id)
      today = Date.today.iso8601

      completed = all.select { |c| %w[fulfilled fulfilled_late missed].include?(c["status"]) }
      on_time = completed.count { |c| c["status"] == "fulfilled" }
      late = completed.count { |c| c["status"] == "fulfilled_late" }
      missed = completed.count { |c| c["status"] == "missed" }
      active = all.select { |c| %w[pending in_progress].include?(c["status"]) }
      overdue = active.select { |c| c["deadline"] && c["deadline"] < today }

      by_category = all.group_by { |c| c["category"] || "general" }.map do |cat, rows|
        comp = rows.select { |r| %w[fulfilled fulfilled_late missed].include?(r["status"]) }
        ok = comp.count { |r| r["status"] == "fulfilled" }
        ov = rows.count { |r| %w[pending in_progress].include?(r["status"]) && r["deadline"] && r["deadline"] < today }
        struggle = comp.count { |r| r["status"] != "fulfilled" } + ov
        denom = comp.length + ov
        on_time_rate = denom > 0 ? ((denom - struggle).to_f / denom * 100).round : 100
        deltas = comp.select { |r| r["days_delta"] && r["days_delta"].to_i > 0 }.map { |r| r["days_delta"].to_i }
        avg_slip = deltas.any? ? (deltas.sum.to_f / deltas.length).round(1) : 0.0

        {
          category: cat,
          label: humanize_category(cat),
          total: rows.length,
          completed: comp.length,
          on_time: ok,
          late_or_missed: comp.length - ok,
          currently_overdue: ov,
          on_time_rate: on_time_rate,
          avg_days_late: avg_slip,
          risk_flag: denom >= 2 && on_time_rate < 65
        }
      end.sort_by { |c| [c[:on_time_rate], -c[:total]] }

      by_owner = all.group_by { |c| c["owner"] }.map do |owner, rows|
        comp = rows.select { |r| %w[fulfilled fulfilled_late missed].include?(r["status"]) }
        ok = comp.count { |r| r["status"] == "fulfilled" }
        ov = rows.count { |r| %w[pending in_progress].include?(r["status"]) && r["deadline"] && r["deadline"] < today }
        open_cnt = rows.count { |r| %w[pending in_progress].include?(r["status"]) }
        {
          owner: owner,
          total: rows.length,
          open: open_cnt,
          overdue: ov,
          completed: comp.length,
          on_time_rate: comp.any? ? (ok.to_f / comp.length * 100).round : 100
        }
      end.sort_by { |o| [-o[:overdue], o[:on_time_rate]] }

      by_customer = all.group_by { |c| c["customer"] }.map do |customer, rows|
        comp = rows.select { |r| %w[fulfilled fulfilled_late missed].include?(r["status"]) }
        issues = comp.count { |r| r["status"] != "fulfilled" } +
                 rows.count { |r| %w[pending in_progress].include?(r["status"]) && r["deadline"] && r["deadline"] < today }
        {
          customer: customer,
          total: rows.length,
          open: rows.count { |r| %w[pending in_progress].include?(r["status"]) },
          issues_count: issues,
          on_time_rate: comp.any? ? (comp.count { |r| r["status"] == "fulfilled" }.to_f / comp.length * 100).round : 100
        }
      end.sort_by { |c| [-c[:issues_count], -c[:total]] }

      memories = @db.query(<<~SQL, company_id: company_id)
        SELECT hm.*, c.promise
        FROM hindsight_memories hm
        LEFT JOIN commitments c ON c.id = hm.commitment_id
        WHERE hm.company_id = :company_id
        ORDER BY hm.id DESC
        LIMIT 50
      SQL

      {
        summary: {
          total_commitments: all.length,
          completed: completed.length,
          on_time: on_time,
          fulfilled_late: late,
          missed: missed,
          active: active.length,
          overdue: overdue.length,
          overall_on_time_rate: completed.any? ? (on_time.to_f / completed.length * 100).round : 100
        },
        by_category: by_category,
        by_owner: by_owner,
        by_customer: by_customer,
        memories: memories
      }
    end

    private

    def humanize_category(cat)
      cat.to_s.tr("_", " ").split.map(&:capitalize).join(" ")
    end

    def parse_date(val)
      return val if val.is_a?(Date)
      return nil if val.nil? || val.to_s.strip.empty?

      Date.parse(val.to_s)
    rescue ArgumentError
      nil
    end

    def average_positive_delta(rows)
      deltas = rows.map { |r| r["days_delta"]&.to_i }.compact.select { |d| d > 0 }
      return 0.0 if deltas.empty?

      (deltas.sum.to_f / deltas.length).round(1)
    end

    def format_evidence(row)
      delta = row["days_delta"].to_i
      detail = row["status"] == "missed" ? "missed" : "delivered +#{delta}d late"
      "\"#{row['promise']}\" for #{row['customer']} (#{row['owner']}) — #{detail}"
    end

    def build_lesson(commitment, outcome:, days_delta:, lead_time:)
      cat = humanize_category(commitment["category"])
      lt = lead_time ? " (given #{lead_time}d lead time)" : ""
      case outcome
      when "on_time"
        "Delivered #{cat} promise '#{commitment['promise']}' for #{commitment['customer']} on time#{lt}."
      when "late"
        "#{cat} promise '#{commitment['promise']}' for #{commitment['customer']} slipped by #{days_delta} day(s)#{lt}; add buffer for similar requests."
      else
        "Missed #{cat} promise '#{commitment['promise']}' for #{commitment['customer']}#{lt}; company struggled to fulfil under this scope/timeline."
      end
    end

    def build_recommendation(level:, category:, lead_days:, target_deadline:, ref_promised:, cat_rows:)
      return "Historical signals look healthy. Confirm acceptance criteria with the customer in writing." if level == "low"

      completed_cat = cat_rows.select { |r| r["lead_time_days"] && r["status"] != "missed" }
      suggested_days = if completed_cat.any?
                         actuals = completed_cat.map { |r| [r["lead_time_days"].to_i + [r["days_delta"].to_i, 0].max, 3].max }
                         (actuals.sum.to_f / actuals.length).ceil + 2
                       else
                         lead_days ? [lead_days * 2, 7].max : 10
                       end
      safer_date = (ref_promised + suggested_days).iso8601

      "Risk is #{level.upcase} for '#{humanize_category(category)}'. Consider committing to an initial discovery/milestone first and setting the target delivery date to #{safer_date} (~#{suggested_days} days lead time) with explicit engineering sign-off."
    end

    def extract_keywords(text)
      stop = %w[the and for with that this will can from your our into have been about deliver send provide]
      text.to_s.downcase.scan(/[a-z0-9]{4,}/).uniq - stop
    end
  end
end
