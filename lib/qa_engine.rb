# frozen_string_literal: true

require "json"
require "time"
require "date"

module PromiseLedger
  class QAEngine
    def initialize(db, commitment_service:, hindsight:)
      @db = db
      @commitments = commitment_service
      @hindsight = hindsight
    end

    def history(company_id:)
      rows = @db.query(
        "SELECT * FROM ai_conversations WHERE company_id = :company_id ORDER BY id DESC LIMIT 30",
        company_id: company_id
      )
      rows.map do |r|
        r.merge("cited_commitment_ids" => (JSON.parse(r["cited_commitment_ids"] || "[]") rescue []))
      end
    end

    def ask(company_id:, user_id:, question:, llm_client: nil)
      q = question.to_s.strip
      raise ArgumentError, "Question cannot be empty" if q.empty?

      all_commitments = @commitments.list(company_id: company_id)
      patterns = @hindsight.summarize_patterns(company_id)
      emails = @db.query("SELECT id, sender, subject, received_at FROM emails WHERE company_id = :cid ORDER BY received_at DESC LIMIT 20", cid: company_id)
      meetings = @db.query("SELECT id, title, meeting_date, summary FROM meetings WHERE company_id = :cid ORDER BY meeting_date DESC LIMIT 20", cid: company_id)

      answer = nil
      cited_ids = []

      if llm_client&.enabled?
        llm_res = ask_via_llm(
          llm_client: llm_client,
          question: q,
          commitments: all_commitments,
          patterns: patterns,
          emails: emails,
          meetings: meetings
        )
        if llm_res
          answer = llm_res[:answer]
          cited_ids = llm_res[:cited_ids]
        end
      end

      if answer.nil?
        builtin = answer_builtin(
          question: q,
          commitments: all_commitments,
          patterns: patterns,
          emails: emails,
          meetings: meetings
        )
        answer = builtin[:answer]
        cited_ids = builtin[:cited_ids]
      end

      now = Time.now.utc.iso8601
      conv_id = @db.insert(<<~SQL, company_id: company_id, user_id: user_id, question: q, answer: answer, cited: JSON.generate(cited_ids), now: now)
        INSERT INTO ai_conversations (company_id, user_id, question, answer, cited_commitment_ids, created_at)
        VALUES (:company_id, :user_id, :question, :answer, :cited, :now)
      SQL

      cited_items = all_commitments.select { |c| cited_ids.include?(c["id"]) }

      {
        id: conv_id,
        question: q,
        answer: answer,
        cited_commitment_ids: cited_ids,
        cited_commitments: cited_items,
        created_at: now
      }
    end

    private

    def answer_builtin(question:, commitments:, patterns:, emails:, meetings:)
      ql = question.downcase
      today = Date.today
      soon = (today + 7).iso8601

      matched_customers = commitments.map { |c| c["customer"] }.uniq.select { |cust| ql.include?(cust.downcase) }
      matched_owners = commitments.map { |c| c["owner"] }.uniq.select { |own| ql.include?(own.downcase) || ql.include?(own.downcase.split.first.to_s) }

      # 1. Customer-specific query
      if matched_customers.any?
        cust = matched_customers.first
        rows = commitments.select { |c| c["customer"].casecmp?(cust) }
        overdue = rows.select { |r| r["is_overdue"] }
        active = rows.select { |r| %w[pending in_progress].include?(r["status"]) }
        comp = rows.select { |r| %w[fulfilled fulfilled_late missed].include?(r["status"]) }
        on_time = comp.count { |r| r["status"] == "fulfilled" }

        lines = ["Here is the commitment history for **#{cust}** (#{rows.length} total: #{active.length} active, #{overdue.length} overdue):"]
        if comp.any?
          lines << "- Historical on-time delivery for #{cust}: #{(on_time.to_f / comp.length * 100).round}% (#{on_time}/#{comp.length} completed)."
        end
        rows.first(6).each do |r|
          lines << "- [Commitment #{r['id']}] #{r['promise']} — Owner: #{r['owner']}, Due: #{r['deadline'] || 'TBD'}, Status: #{r['effective_status'].upcase}"
        end
        return { answer: lines.join("\n"), cited_ids: rows.first(6).map { |r| r["id"] } }
      end

      # 2. Owner-specific query
      if matched_owners.any?
        owner = matched_owners.first
        rows = commitments.select { |c| c["owner"].casecmp?(owner) }
        overdue = rows.select { |r| r["is_overdue"] }
        open_rows = rows.select { |r| %w[pending in_progress].include?(r["status"]) }
        stat = patterns[:by_owner].find { |o| o[:owner].casecmp?(owner) }
        rate_str = stat ? "#{stat[:on_time_rate]}% historical on-time rate" : "no completed items yet"

        lines = ["**#{owner}** currently has #{open_rows.length} open commitment(s) (#{overdue.length} overdue) and a #{rate_str}:"]
        rows.first(6).each do |r|
          lines << "- [Commitment #{r['id']}] #{r['promise']} (for #{r['customer']}) — Due: #{r['deadline'] || 'TBD'}, Status: #{r['effective_status'].upcase}"
        end
        return { answer: lines.join("\n"), cited_ids: rows.first(6).map { |r| r["id"] } }
      end

      # 3. Overdue commitments
      if ql.match?(/\b(overdue|late|behind|slipped|missed)\b/)
        overdue = commitments.select { |c| c["is_overdue"] }
        missed_or_late = commitments.select { |c| %w[missed fulfilled_late].include?(c["status"]) }
        lines = []
        if overdue.any?
          lines << "There are **#{overdue.length} currently overdue commitment(s)**:"
          overdue.each do |r|
            days = r["days_until_deadline"] ? r["days_until_deadline"].abs : "?"
            lines << "- [Commitment #{r['id']}] **#{r['promise']}** for #{r['customer']} (Owner: #{r['owner']}, was due #{r['deadline']}, #{days}d overdue)"
          end
        else
          lines << "There are currently **0 overdue active commitments**."
        end
        if missed_or_late.any?
          lines << "\nHistorical misses / late deliveries (#{missed_or_late.length}):"
          missed_or_late.first(4).each do |r|
            lines << "- [Commitment #{r['id']}] #{r['promise']} (#{r['customer']}) — #{r['status'].tr('_', ' ')}"
          end
        end
        cited = (overdue + missed_or_late.first(4)).map { |r| r["id"] }.uniq
        return { answer: lines.join("\n"), cited_ids: cited }
      end

      # 4. Hindsight / struggles / patterns / risk / reliability
      if ql.match?(/\b(struggle|pattern|hindsight|risk|fail|reliab|history|trend|why|weakness|on-time|rate)\b/)
        sum = patterns[:summary]
        risky_cats = patterns[:by_category].select { |c| c[:risk_flag] || c[:on_time_rate] < 75 }
        lines = [
          "**Hindsight Business Summary**: #{sum[:total_commitments]} total commitments tracked, #{sum[:overall_on_time_rate]}% overall on-time rate (#{sum[:on_time]} on-time, #{sum[:fulfilled_late]} late, #{sum[:missed]} missed, #{sum[:overdue]} currently overdue)."
        ]
        if risky_cats.any?
          lines << "\n**Areas your company historically struggles to fulfil:**"
          risky_cats.each do |c|
            lines << "- **#{c[:label]}**: #{c[:on_time_rate]}% on-time rate (#{c[:late_or_missed]} late/missed, #{c[:currently_overdue]} overdue#{c[:avg_days_late] > 0 ? ", avg +#{c[:avg_days_late]}d late" : ''})."
          end
        end
        if patterns[:memories].any?
          lines << "\n**Recent Hindsight Lessons:**"
          patterns[:memories].first(4).each do |m|
            lines << "- #{m['lesson']}"
          end
        end
        cited = patterns[:memories].first(4).map { |m| m["commitment_id"] }.compact
        return { answer: lines.join("\n"), cited_ids: cited }
      end

      # 5. Upcoming deadlines
      if ql.match?(/\b(due|upcoming|this week|next week|soon|deadline|schedule)\b/)
        upcoming = commitments.select { |c| %w[pending in_progress].include?(c["status"]) && c["deadline"] && c["deadline"] <= soon }
        if upcoming.any?
          lines = ["**#{upcoming.length} active commitment(s) due within 7 days (or already overdue):**"]
          upcoming.each do |r|
            lines << "- [Commitment #{r['id']}] #{r['promise']} for #{r['customer']} — Owner: #{r['owner']}, Due: #{r['deadline']} (#{r['effective_status']})"
          end
          return { answer: lines.join("\n"), cited_ids: upcoming.map { |r| r["id"] } }
        else
          return { answer: "No active commitments are due within the next 7 days.", cited_ids: [] }
        end
      end

      # 6. Meetings or emails source overview
      if ql.match?(/\b(meeting|transcript|call|recording)\b/)
        m_items = commitments.select { |c| c["source_type"] == "meeting" }
        lines = ["Found **#{meetings.length} meeting(s)** and **#{m_items.length} commitment(s)** extracted from meetings:"]
        m_items.first(6).each do |r|
          lines << "- [Commitment #{r['id']}] #{r['promise']} (#{r['customer']}, Owner: #{r['owner']}, Due: #{r['deadline'] || 'TBD'})"
        end
        return { answer: lines.join("\n"), cited_ids: m_items.first(6).map { |r| r["id"] } }
      end

      if ql.match?(/\b(email|inbox|mail)\b/)
        e_items = commitments.select { |c| c["source_type"] == "email" }
        lines = ["Found **#{emails.length} authorized email(s)** and **#{e_items.length} commitment(s)** extracted from email:"]
        e_items.first(6).each do |r|
          lines << "- [Commitment #{r['id']}] #{r['promise']} (#{r['customer']}, Owner: #{r['owner']}, Due: #{r['deadline'] || 'TBD'})"
        end
        return { answer: lines.join("\n"), cited_ids: e_items.first(6).map { |r| r["id"] } }
      end

      # 7. Keyword search fallback across commitments
      tokens = ql.scan(/[a-z0-9]{3,}/) - %w[what which when where who how are the and for our with about have any]
      scored = commitments.map do |c|
        hay = "#{c['promise']} #{c['customer']} #{c['owner']} #{c['category']} #{c['evidence_quote']}".downcase
        hits = tokens.count { |t| hay.include?(t) }
        [hits, c]
      end.select { |hits, _| hits > 0 }.sort_by { |hits, _| -hits }

      if scored.any?
        top = scored.first(5).map(&:last)
        lines = ["Found #{scored.length} commitment(s) matching your question:"]
        top.each do |r|
          lines << "- [Commitment #{r['id']}] #{r['promise']} (Customer: #{r['customer']}, Owner: #{r['owner']}, Due: #{r['deadline'] || 'TBD'}, Status: #{r['effective_status'].upcase})"
        end
        return { answer: lines.join("\n"), cited_ids: top.map { |r| r["id"] } }
      end

      # 8. Executive summary default
      sum = patterns[:summary]
      top_active = commitments.select { |c| %w[pending in_progress].include?(c["status"]) }.first(5)
      lines = [
        "Workspace Overview: **#{sum[:total_commitments]} commitments** (#{sum[:active]} active, …11049 tokens truncated…ne On Time",
    fulfilled_late: "Done Late",
    missed: "Missed",
    overdue: "Overdue",
    cancelled: "Cancelled"
  };
  const sourceLabels = { email: "Email", meeting: "Meeting", manual: "Added manually" };

  tbody.innerHTML = filtered
    .map((c) => {
      const stText = statusLabels[c.effective_status] || c.effective_status.replace("_", " ");
      const statusBadge = `<span class="badge badge-${escapeHtml(c.effective_status)}">${escapeHtml(stText)}</span>`;
      const riskBadge = `<span class="badge badge-${escapeHtml(c.risk_level)}">${escapeHtml(c.risk_level)} (${escapeHtml(c.risk_score)})</span>`;
      const deadlineText = c.deadline
        ? `<span class="tabular">${escapeHtml(c.deadline)}</span>${c.is_overdue ? `<div class="small-meta" style="color:#f87171">${Math.abs(c.days_until_deadline || 0)} days overdue</div>` : ""}`
        : '<span class="muted">No date set</span>';
      const active = c.status === "pending" || c.status === "in_progress";
      const srcLabel = sourceLabels[c.source_type] || c.source_type;

      return `
      <tr>
        <td>
          <strong>${escapeHtml(c.promise)}</strong>
          <div class="small-meta">${escapeHtml((c.category || "general").replace("_", " "))}${c.evidence_quote ? ` · “${escapeHtml(c.evidence_quote.slice(0, 70))}”` : ""}</div>
        </td>
        <td><strong>${escapeHtml(c.customer)}</strong></td>
        <td>${escapeHtml(c.owner)}</td>
        <td>${deadlineText}</td>
        <td>${statusBadge}</td>
        <td>${riskBadge}</td>
        <td><span class="source-pill">${escapeHtml(srcLabel)}</span></td>
        <td>
          <div class="action-btns">
            ${active ? `<button class="btn btn-success btn-xs" onclick="updateCommitmentStatus(${c.id}, 'fulfilled')">Mark Done</button>` : ""}
            ${active ? `<button class="btn btn-danger btn-xs" onclick="updateCommitmentStatus(${c.id}, 'missed')">Mark Missed</button>` : ""}
            <button class="btn btn-outline btn-xs" onclick="openFollowupModal(${c.id})">Draft Email</button>
          </div>
        </td>
      </tr>`;
    })
    .join("");
}

window.updateCommitmentStatus = async (id, status) => {
  try {
    await api(`/api/commitments/${id}`, { method: "PATCH", body: { status } });
    showToast(status === "fulfilled" ? "Marked done and added to your team's track record." : "Marked missed and saved to Lessons Learned.");
    await loadCommitmentsView();
  } catch (err) {
    showToast(err.message);
  }
};

window.openFollowupModal = (commitmentId) => {
  const c = state.commitments.find((item) => item.id === commitmentId);
  if (!c) return;
  document.getElementById("fu-commitment-id").value = c.id;
  document.getElementById("fu-context").textContent = `Promise for ${c.customer}: "${c.promise}"`;
  const slug = c.customer.toLowerCase().replace(/[^a-z0-9]+/g, "") || "client";
  document.getElementById("fu-to-email").value = `team@${slug}.com`;
  document.getElementById("followup-modal").classList.remove("hidden");
};

function renderRiskAssessment(container, parsed, risk) {
  const score = Number(risk.risk_score || 0);
  const arcLen = 157;
  const targetOffset = arcLen * (1 - Math.min(Math.max(score, 0), 100) / 100);
  const arcColor = risk.risk_level === "critical" || risk.risk_level === "high" ? "#ef4444" : risk.risk_level === "medium" ? "#f59e0b" : "#10b981";
  const warningsHtml = risk.warnings?.length
    ? `<ul style="margin:8px 0;padding-left:18px;">${risk.warnings.map((w) => `<li>${escapeHtml(w)}</li>`).join("")}</ul>`
    : "<p style='margin:6px 0;'>No delay warnings found in your team's past history.</p>";
  const evidenceHtml = risk.evidence?.length
    ? `<div class="small-meta"><strong>Examples from Past Work:</strong><ul style="margin:4px 0 0;padding-left:18px;">${risk.evidence.map((e) => `<li>${escapeHtml(e)}</li>`).join("")}</ul></div>`
    : "";

  container.innerHTML = `
    <div class="risk-box risk-${escapeHtml(risk.risk_level)}">
      <div class="gauge-header">
        <svg class="gauge-svg" viewBox="0 0 120 72">
          <path d="M 10 62 A 50 50 0 0 1 110 62" fill="none" stroke="rgba(148,163,184,0.22)" stroke-width="10" stroke-linecap="round"/>
          <path class="gauge-arc" d="M 10 62 A 50 50 0 0 1 110 62" fill="none" stroke="${arcColor}" stroke-width="10" stroke-linecap="round"
            style="stroke-dasharray:${arcLen};stroke-dashoffset:${arcLen}" data-target-offset="${targetOffset.toFixed(1)}"/>
          <text x="60" y="56" text-anchor="middle" font-size="22" font-weight="800" fill="#f8fafc" class="tabular">${score}</text>
          <text x="60" y="69" text-anchor="middle" font-size="9" font-weight="700" fill="#9eb0d1">RISK / 100</text>
        </svg>
        <div>
          <span class="badge badge-${escapeHtml(risk.risk_level)}">${escapeHtml(risk.risk_level)} delay risk</span>
          <div class="small-meta" style="margin-top:6px;">
            Work Type: <strong>${escapeHtml((parsed.category || "").replace("_", " "))}</strong><br/>
            Customer: <strong>${escapeHtml(parsed.customer)}</strong> · Target Date: <strong class="tabular">${escapeHtml(parsed.deadline || "No date set")}</strong>
          </div>
        </div>
      </div>
      ${warningsHtml}
      ${evidenceHtml}
      <hr class="divider" />
      <div style="font-size:13px;"><strong>Suggested Next Step:</strong> ${escapeHtml(risk.recommendation)}</div>
    </div>
  `;
  requestAnimationFrame(() => {
    const arc = container.querySelector(".gauge-arc");
    if (arc) arc.style.strokeDashoffset = arc.dataset.targetOffset;
  });
}

/* ================= AI ASSISTANT ================= */
async function loadAiView() {
  const hist = await api("/api/ai/history");
  state.aiHistory = hist.history || [];
  const el = document.getElementById("ai-history-list");
  el.innerHTML = state.aiHistory.length
    ? state.aiHistory
        .map((turn) => {
          const cited = (turn.cited_commitment_ids || [])
            .map((id) => `<span class="cited-pill">Commitment ${escapeHtml(id)}</span>`)
            .join("");
          return `<div class="ai-turn"><div class="ai-q">Q: ${escapeHtml(turn.question)}</div><div class="ai-a">${renderSafeAiHtml(turn.answer)}</div>${cited ? `<div class="cited-strip">${cited}</div>` : ""}</div>`;
        })
        .join("")
    : `<div class="empty-state">Ask a question above to query your company's commitment history.</div>`;
}

/* ================= INTEGRATIONS ================= */
async function loadIntegrationsView() {
  switchIntegrationsTab(state.integrationsTab);
}

async function loadEmailsAndDrafts() {
  const [eRes, dRes] = await Promise.all([api("/api/emails"), api("/api/emails/drafts")]);
  state.emails = eRes.emails || [];
  state.drafts = dRes.drafts || [];

  document.getElementById("emails-list").innerHTML = state.emails.length
    ? state.emails
        .map(
          (e) => `
      <div class="list-card">
        <div class="list-card-header"><strong>${escapeHtml(e.subject)}</strong><span class="badge ${e.direction === "outbound" ? "badge-approved_sent" : "badge-medium"}">${escapeHtml(e.direction)}</span></div>
        <div class="small-meta">${escapeHtml(e.sender)} → ${escapeHtml(e.recipients)} · ${escapeHtml(e.received_at.slice(0, 10))}</div>
        <p style="margin:6px 0 0;font-size:12.5px;white-space:pre-wrap;color:var(--text-soft);">${escapeHtml(e.body)}</p>
      </div>`
        )
        .join("")
    : `<div class="empty-state">No authorized emails ingested yet. Use the form above or Sync Inbox.</div>`;

  document.getElementById("drafts-list").innerHTML = state.drafts.length
    ? state.drafts
        .map((d) => {
          const pending = d.status === "pending_approval";
          return `
        <div class="list-card">
          <div class="list-card-header"><strong>${escapeHtml(d.commitment_customer || "Customer")}</strong><span class="badge badge-${escapeHtml(d.status)}">${escapeHtml(d.status.replace("_", " "))}</span></div>
          <div class="small-meta">Commitment: ${escapeHtml(d.commitment_promise || "General follow-up")}</div>
          ${
            pending
              ? `<div class="stack-form" style="margin-top:8px;">
                  <label>To <input type="email" id="draft-to-${d.id}" value="${escapeHtml(d.to_email)}" /></label>
                  <label>Subject <input type="text" id="draft-subj-${d.id}" value="${escapeHtml(d.subject)}" /></label>
                  <label>Body <textarea rows="4" id="draft-body-${d.id}">${escapeHtml(d.body)}</textarea></label>
                  <div class="action-btns">
                    <button class="btn btn-success btn-sm" onclick="approveAndSendDraft(this, ${d.id})">Approve &amp; Send</button>
                    <button class="btn btn-outline btn-sm" onclick="rejectDraft(${d.id})">Reject</button>
                  </div>
                </div>`
              : `<div class="small-meta" style="margin-top:6px;">To: ${escapeHtml(d.to_email)} · ${escapeHtml(d.subject)}</div>
                 <p style="margin:6px 0;font-size:12.5px;white-space:pre-wrap;color:var(--text-soft);">${escapeHtml(d.body)}</p>
                 ${d.approved_by_name ? `<div class="small-meta">Approved by <strong>${escapeHtml(d.approved_by_name)}</strong> (${escapeHtml(d.delivery_mode)})</div>` : ""}`
          }
        </div>`;
        })
        .join("")
    : `<div class="empty-state">No follow-up drafts yet. Open the Promises tab and click Draft Email on any item.</div>`;
}

window.approveAndSendDraft = async (btn, id) => {
  await withButtonLoading(btn, async () => {
    try {
      const to_email = document.getElementById(`draft-to-${id}`).value;
      const subject = document.getElementById(`draft-subj-${id}`).value;
      const body = document.getElementById(`draft-body-${id}`).value;
      const res = await api(`/api/emails/drafts/${id}/approve-and-send`, { method: "POST", body: { to_email, subject, body } });
      showToast(`Approved and sent (${res.draft.delivery_mode}).`);
      await loadEmailsAndDrafts();
    } catch (err) {
      showToast(err.message);
    }
  });
};

window.rejectDraft = async (id) => {
  try {
    await api(`/api/emails/drafts/${id}/reject`, { method: "POST" });
    showToast("Draft rejected.");
    await loadEmailsAndDrafts();
  } catch (err) {
    showToast(err.message);
  }
};

async function loadMeetings() {
  const data = await api("/api/meetings");
  state.meetings = data.meetings || [];
  document.getElementById("meetings-list").innerHTML = state.meetings.length
    ? state.meetings
        .map(
          (m) => `
      <div class="list-card">
        <div class="list-card-header"><strong>${escapeHtml(m.title)}</strong><span class="badge badge-medium">${escapeHtml(m.source_type)}</span></div>
        <div class="small-meta">Date: ${escapeHtml(m.meeting_date)} · ${(m.participants || []).map(escapeHtml).join(", ") || "No participants listed"}</div>
        <p style="margin:6px 0 0;font-size:12.5px;white-space:pre-wrap;color:var(--text-soft);">${escapeHtml(m.transcript.slice(0, 450))}${m.transcript.length > 450 ? "..." : ""}</p>
      </div>`
        )
        .join("")
    : `<div class="empty-state">No meetings uploaded yet. Upload a transcript or recording on the left.</div>`;
}

/* ================= ANALYTICS ================= */
async function loadAnalyticsView() {
  const data = await api("/api/hindsight");
  state.hindsight = data;

  document.getElementById("hindsight-categories-tbody").innerHTML = (data.by_category || []).length
    ? data.by_category
        .map(
          (c) => `
      <tr>
        <td><strong>${escapeHtml(c.label)}</strong> ${c.risk_flag ? `<span class="badge badge-high">Often Late</span>` : ""}</td>
        <td class="tabular">${c.total}</td>
        <td class="tabular"><strong>${c.on_time_rate}%</strong></td>
        <td class="tabular">${c.late_or_missed}</td>
        <td class="tabular">${c.currently_overdue}</td>
        <td class="tabular">${c.avg_days_late > 0 ? `+${c.avg_days_late}d` : "—"}</td>
      </tr>`
        )
        .join("")
    : `<tr><td colspan="6" class="empty-state">No category analytics yet. Log commitments to see category performance.</td></tr>`;

  document.getElementById("hindsight-customers-tbody").innerHTML = (data.by_customer || []).length
    ? data.by_customer
        .map(
          (c) => `
      <tr>
        <td><strong>${escapeHtml(c.customer)}</strong></td>
        <td class="tabular">${c.total}</td>
        <td class="tabular">${c.open}</td>
        <td class="tabular">${c.issues_count}</td>
        <td class="tabular"><strong>${c.on_time_rate}%</strong></td>
      </tr>`
        )
        .join("")
    : `<tr><td colspan="5" class="empty-state">No customer commitment history yet.</td></tr>`;

  document.getElementById("hindsight-owners-tbody").innerHTML = (data.by_owner || []).length
    ? data.by_owner
        .map(
          (o) => `
      <tr>
        <td><strong>${escapeHtml(o.owner)}</strong></td>
        <td class="tabular">${o.open}</td>
        <td class="tabular">${o.overdue}</td>
        <td class="tabular">${o.completed}</td>
        <td class="tabular"><strong>${o.on_time_rate}%</strong></td>
      </tr>`
        )
        .join("")
    : `<tr><td colspan="5" class="empty-state">No owner reliability records yet.</td></tr>`;

  document.getElementById("hindsight-memories-list").innerHTML = (data.memories || []).length
    ? data.memories
        .map(
          (m) => `
      <div class="timeline-item">
        <span class="timeline-dot dot-${escapeHtml(m.outcome)}"></span>
        <div class="list-card-header">
          <span class="badge badge-${m.outcome === "on_time" ? "fulfilled" : m.outcome === "late" ? "fulfilled_late" : "missed"}">${escapeHtml(m.outcome.replace("_", " "))}</span>
          <span class="small-meta tabular">${escapeHtml((m.category || "").replace("_", " "))} · ${escapeHtml(m.created_at.slice(0, 10))}</span>
        </div>
        <div style="font-size:12.5px;color:var(--text-soft);">${escapeHtml(m.lesson)}</div>
      </div>`
        )
        .join("")
    : `<div class="empty-state">No hindsight lessons yet. Fulfil or mark a commitment as missed to build institutional memory.</div>`;
}

/* ================= SETTINGS ================= */
async function loadSettingsView() {
  switchSettingsTab(state.settingsTab);
}

async function loadSettingsAndMembers() {
  const [sRes, mRes] = await Promise.all([api("/api/workspace/settings"), api("/api/workspace/members")]);
  const s = sRes.settings || {};
  const form = document.getElementById("settings-form");
  form.authorized_addresses.value = (s.authorized_addresses || []).join(", ");
  form.email_provider.value = s.email_provider || "sandbox_inbox";
  form.email_username.value = s.email_username || "";
  form.imap_host.value = s.imap_host || "";
  form.smtp_host.value = s.smtp_host || "";
  form.llm_provider.value = s.llm_provider || "builtin";
  form.llm_model.value = s.llm_model || "";

  const members = mRes.members || [];
  document.getElementById("members-list").innerHTML = members.length
    ? members
        .map(
          (m) => `
      <div class="list-card">
        <div class="list-card-header"><strong>${escapeHtml(m.name)}</strong><span class="badge badge-medium">${escapeHtml(m.role)}</span></div>
        <div class="small-meta">${escapeHtml(m.email)}</div>
      </div>`
        )
        .join("")
    : `<div class="empty-state">No team members found in this workspace.</div>`;
}

window.switchView = switchView;
window.openRiskCheckOnCommitments = openRiskCheckOnCommitments;

document.addEventListener("DOMContentLoaded", () => {
  document.querySelectorAll("[data-auth-tab]").forEach((b) => {
    b.addEventListener("click", () => switchAuthTab(b.dataset.authTab));
  });

  document.getElementById("login-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const errEl = document.getElementById("login-error");
    errEl.classList.add("hidden");
    const btn = e.target.querySelector('button[type="submit"]');
    await withButtonLoading(btn, async () => {
      try {
        const fd = new FormData(e.target);
        const session = await api("/api/auth/login", { method: "POST", body: Object.fromEntries(fd.entries()) });
        enterApp(session);
      } catch (err) {
        errEl.textContent = err.message;
        errEl.classList.remove("hidden");
      }
    });
  });

  document.getElementById("register-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const errEl = document.getElementById("register-error");
    errEl.classList.add("hidden");
    const btn = e.target.querySelector('button[type="submit"]');
    await withButtonLoading(btn, async () => {
      try {
        const fd = new FormData(e.target);
        const payload = Object.fromEntries(fd.entries());
        payload.seed_demo = e.target.seed_demo.checked;
        const session = await api("/api/auth/register", { method: "POST", body: payload });
        enterApp(session);
        showToast(`Workspace "${session.company.name}" created with full access.`);
      } catch (err) {
        errEl.textContent = err.message;
        errEl.classList.remove("hidden");
      }
    });
  });

  document.querySelectorAll(".nav-item").forEach((b) => b.addEventListener("click", () => switchView(b.dataset.view)));
  document.querySelectorAll("#integrations-subtabs .subtab-btn").forEach((b) => b.addEventListener("click", () => switchIntegrationsTab(b.dataset.intTab)));
  document.querySelectorAll("#settings-subtabs .subtab-btn").forEach((b) => b.addEventListener("click", () => switchSettingsTab(b.dataset.setTab)));

  document.getElementById("topbar-profile-btn").addEventListener("click", () => switchView("settings"));
  document.getElementById("dash-view-all-btn").addEventListener("click", () => switchView("commitments"));
  document.getElementById("dash-risk-check-btn").addEventListener("click", openRiskCheckOnCommitments);

  // Global search + Cmd+K
  const gSearch = document.getElementById("global-search-input");
  document.addEventListener("keydown", (e) => {
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "k") {
      e.preventDefault();
      gSearch.focus();
    }
  });
  gSearch.addEventListener("keydown", (e) => {
    if (e.key === "Enter" && gSearch.value.trim()) {
      const q = gSearch.value.trim();
      if (q.endsWith("?")) {
        switchView("ai");
        document.getElementById("ai-question-input").value = q;
        document.getElementById("ai-ask-form").dispatchEvent(new Event("submit"));
      } else {
        switchView("commitments");
        document.getElementById("filter-search").value = q;
        renderCommitmentsTable();
      }
    }
  });

  // Notifications popover
  const bellBtn = document.getElementById("notif-bell-btn");
  const notifPop = document.getElementById("notif-popover");
  bellBtn.addEventListener("click", (e) => {
    e.stopPropagation();
    notifPop.classList.toggle("hidden");
  });
  document.addEventListener("click", () => notifPop.classList.add("hidden"));

  // Chart range pills
  document.querySelectorAll("#chart-range-pills .range-pill").forEach((p) => {
    p.addEventListener("click", () => {
      state.chartRange = p.dataset.range;
      document.querySelectorAll("#chart-range-pills .range-pill").forEach((x) => x.classList.toggle("active", x.dataset.range === state.chartRange));
      renderCommitmentOverviewChart(state.commitments);
    });
  });

  // Embedded Ask Pactum widget
  document.querySelectorAll("[data-dash-ai]").forEach((btn) => {
    btn.addEventListener("click", () => {
      document.getElementById("dash-ai-input").value = btn.dataset.dashAi;
      document.getElementById("dash-ai-form").dispatchEvent(new Event("submit"));
    });
  });

  document.getElementById("dash-ai-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const input = document.getElementById("dash-ai-input");
    const q = input.value.trim();
    if (!q) return;
    try {
      const res = await api("/api/ai/ask", { method: "POST", body: { question: q } });
      input.value = "";
      state.aiHistory.unshift(res);
      renderDashboardAiWidget();
    } catch (err) {
      showToast(err.message);
    }
  });

  document.getElementById("logout-btn").addEventListener("click", async () => {
    await api("/api/auth/logout", { method: "POST" });
    location.reload();
  });

  document.getElementById("seed-demo-btn").addEventListener("click", async (e) => {
    await withButtonLoading(e.currentTarget, async () => {
      try {
        const res = await api("/api/workspace/seed-demo", { method: "POST" });
        showToast(res.message);
      } catch (err) {
        showToast(err.message);
      }
    });
  });

  document.getElementById("onboarding-seed-btn").addEventListener("click", async (e) => {
    await withButtonLoading(e.currentTarget, async () => {
      try {
        const res = await api("/api/workspace/seed-demo", { method: "POST" });
        showToast(res.message);
        await loadDashboard();
      } catch (err) {
        showToast(err.message);
      }
    });
  });

  document.getElementById("filter-search").addEventListener("input", renderCommitmentsTable);
  document.getElementById("filter-status").addEventListener("change", renderCommitmentsTable);

  // Risk Guardrail drawer
  const riskPanel = document.getElementById("risk-guardrail-panel");
  document.getElementById("open-risk-drawer-btn").addEventListener("click", () => riskPanel.classList.toggle("hidden"));
  document.getElementById("close-risk-panel-btn").addEventListener("click", () => riskPanel.classList.add("hidden"));

  document.getElementById("fill-risky-sample").addEventListener("click", () => {
    document.getElementById("rc-promise").value = "We will deliver a custom NetSuite ERP integration for Acme Corp within 2 days.";
    document.getElementById("rc-customer").value = "Acme Corp";
    document.getElementById("rc-owner").value = state.user?.name || "Marcus Vance";
  });

  document.getElementById("fill-safe-sample").addEventListener("click", () => {
    document.getElementById("rc-promise").value = "We will run an onboarding training workshop for Orbital Health in 10 days.";
    document.getElementById("rc-customer").value = "Orbital Health";
    document.getElementById("rc-owner").value = state.user?.name || "";
  });

  document.getElementById("risk-check-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const btn = e.target.querySelector('button[type="submit"]');
    await withButtonLoading(btn, async () => {
      try {
        const fd = new FormData(e.target);
        const data = await api("/api/risk-check", { method: "POST", body: Object.fromEntries(fd.entries()) });
        renderRiskAssessment(document.getElementById("risk-result-body"), data.parsed, data.risk);
      } catch (err) {
        showToast(err.message);
      }
    });
  });

  // New Commitment modal (opened from either Dashboard or Commitments page)
  const ncModal = document.getElementById("new-commitment-modal");
  const openNcModal = () => {
    document.getElementById("nc-risk-preview").classList.add("hidden");
    ncModal.classList.remove("hidden");
  };
  document.getElementById("open-new-commitment-btn").addEventListener("click", openNcModal);
  document.getElementById("dash-new-commitment-btn").addEventListener("click", openNcModal);
  document.getElementById("close-new-modal").addEventListener("click", () => ncModal.classList.add("hidden"));

  document.getElementById("nc-check-risk-btn").addEventListener("click", async (e) => {
    const preview = document.getElementById("nc-risk-preview");
    await withButtonLoading(e.currentTarget, async () => {
      try {
        const data = await api("/api/risk-check", {
          method: "POST",
          body: {
            promise: document.getElementById("nc-promise").value,
            customer: document.getElementById("nc-customer").value,
            owner: document.getElementById("nc-owner").value,
            deadline: document.getElementById("nc-deadline").value,
            category: document.getElementById("nc-category").value
          }
        });
        preview.classList.remove("hidden");
        renderRiskAssessment(preview, data.parsed, data.risk);
      } catch (err) {
        showToast(err.message);
      }
    });
  });

  document.getElementById("new-commitment-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const btn = e.target.querySelector('button[type="submit"]');
    await withButtonLoading(btn, async () => {
      try {
        const fd = new FormData(e.target);
        const res = await api("/api/commitments", { method: "POST", body: Object.fromEntries(fd.entries()) });
        ncModal.classList.add("hidden");
        e.target.reset();
        if (res.risk_assessment?.should_warn) {
          showToast(`Saved with ${res.risk_assessment.risk_level.toUpperCase()} risk alert (${res.risk_assessment.risk_score}/100).`);
        } else {
          showToast("Commitment saved.");
        }
        if (state.currentView === "dashboard") await loadDashboard();
        else await loadCommitmentsView();
      } catch (err) {
        showToast(err.message);
      }
    });
  });

  // Emails & Follow-ups
  document.getElementById("ingest-email-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const btn = e.target.querySelector('button[type="submit"]');
    await withButtonLoading(btn, async () => {
      try {
        const fd = new FormData(e.target);
        const res = await api("/api/emails/ingest", { method: "POST", body: Object.fromEntries(fd.entries()) });
        showToast(`Authorized email ingested; extracted ${res.extracted_commitments.length} commitment(s).`);
        await loadEmailsAndDrafts();
      } catch (err) {
        showToast(err.message);
      }
    });
  });

  document.getElementById("sync-inbox-btn").addEventListener("click", async (e) => {
    await withButtonLoading(e.currentTarget, async () => {
      try {
        const res = await api("/api/emails/sync", { method: "POST" });
        showToast(res.error || `Synced ${res.synced_emails} email(s).`);
        await loadEmailsAndDrafts();
      } catch (err) {
        showToast(err.message);
      }
    });
  });

  const fuModal = document.getElementById("followup-modal");
  document.getElementById("close-followup-modal").addEventListener("click", () => fuModal.classList.add("hidden"));
  document.getElementById("followup-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const btn = e.target.querySelector('button[type="submit"]');
    await withButtonLoading(btn, async () => {
      try {
        const fd = new FormData(e.target);
        await api("/api/emails/drafts", { method: "POST", body: Object.fromEntries(fd.entries()) });
        fuModal.classList.add("hidden");
        showToast("Follow-up draft generated for approval.");
        switchView("integrations");
        switchIntegrationsTab("emails");
      } catch (err) {
        showToast(err.message);
      }
    });
  });

  // Meetings Dropzone & Upload
  const dropzone = document.getElementById("meeting-dropzone");
  const fileInput = document.getElementById("meeting-file-input");
  const dzLabel = document.getElementById("dropzone-label");
  const updateDropzoneLabel = () => {
    const f = fileInput.files && fileInput.files[0];
    dzLabel.innerHTML = f ? `<strong>${escapeHtml(f.name)}</strong> (${Math.max(1, Math.round(f.size / 1024))} KB)` : `<strong>Click to upload</strong> or drag &amp; drop transcript / recording`;
  };
  fileInput.addEventListener("change", updateDropzoneLabel);
  ["dragenter", "dragover"].forEach((ev) => dropzone.addEventListener(ev, (e) => { e.preventDefault(); dropzone.classList.add("drag-over"); }));
  ["dragleave", "drop"].forEach((ev) => dropzone.addEventListener(ev, (e) => { e.preventDefault(); dropzone.classList.remove("drag-over"); }));
  dropzone.addEventListener("drop", (e) => {
    if (e.dataTransfer?.files?.length) {
      fileInput.files = e.dataTransfer.files;
      updateDropzoneLabel();
    }
  });

  document.getElementById("meeting-upload-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const btn = e.target.querySelector('button[type="submit"]');
    await withButtonLoading(btn, async () => {
      try {
        const fd = new FormData(e.target);
        const res = await api("/api/meetings/upload", { method: "POST", body: fd });
        showToast(`Meeting processed; extracted ${res.extracted_commitments.length} commitment(s).`);
        e.target.reset();
        updateDropzoneLabel();
        await loadMeetings();
      } catch (err) {
        showToast(err.message);
      }
    });
  });

  // Full AI Assistant
  document.querySelectorAll("[data-ai-prompt]").forEach((btn) => {
    btn.addEventListener("click", () => {
      document.getElementById("ai-question-input").value = btn.dataset.aiPrompt;
      document.getElementById("ai-ask-form").dispatchEvent(new Event("submit"));
    });
  });

  document.getElementById("ai-ask-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const input = document.getElementById("ai-question-input");
    const thinking = document.getElementById("ai-thinking");
    const q = input.value.trim();
    if (!q) return;
    thinking.classList.remove("hidden");
    try {
      const res = await api("/api/ai/ask", { method: "POST", body: { question: q } });
      input.value = "";
      state.aiHistory.unshift(res);
      await loadAiView();
    } catch (err) {
      showToast(err.message);
    } finally {
      thinking.classList.add("hidden");
    }
  });

  // Settings Workspace & Team
  document.getElementById("settings-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const btn = e.target.querySelector('button[type="submit"]');
    await withButtonLoading(btn, async () => {
      try {
        const fd = new FormData(e.target);
        await api("/api/workspace/settings", { method: "PUT", body: Object.fromEntries(fd.entries()) });
        showToast("Workspace settings saved.");
      } catch (err) {
        showToast(err.message);
      }
    });
  });

  document.getElementById("add-member-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const btn = e.target.querySelector('button[type="submit"]');
    await withButtonLoading(btn, async () => {
      try {
        const fd = new FormData(e.target);
        await api("/api/workspace/members", { method: "POST", body: Object.fromEntries(fd.entries()) });
        e.target.reset();
        showToast("Team member added.");
        await loadSettingsAndMembers();
      } catch (err) {
        showToast(err.message);
      }
    });
  });

  initSession();
});
