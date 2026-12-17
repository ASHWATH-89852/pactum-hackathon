const state = {
  user: null,
  company: null,
  chartRange: "1M",
  dashboard: null,
  commitments: [],
  emails: [],
  drafts: [],
  meetings: [],
  hindsight: null,
  aiHistory: [],
  currentView: "dashboard",
  integrationsTab: "emails",
  settingsTab: "workspace"
};

async function api(path, options = {}) {
  const opts = { credentials: "same-origin", ...options };
  if (opts.body && !(opts.body instanceof FormData)) {
    opts.headers = { "Content-Type": "application/json", ...(opts.headers || {}) };
    if (typeof opts.body !== "string") opts.body = JSON.stringify(opts.body);
  }
  const res = await fetch(path, opts);
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.error || `Request failed (${res.status})`);
  return data;
}

function escapeHtml(str) {
  return String(str ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function formatInlineSafe(escapedLine) {
  // Convert **bold** into <strong>bold</strong>, then strip any stray **, *, or # characters
  let out = escapedLine.replace(/\*\*([^*\n]+?)\*\*/g, "<strong>$1</strong>");
  out = out.replace(/\*\*/g, "").replace(/#/g, "");
  return out;
}

function renderSafeAiHtml(rawText) {
  const safe = escapeHtml(rawText || "");
  const lines = safe.split(/\r?\n/);
  const parts = [];
  let inList = false;

  const closeList = () => {
    if (inList) {
      parts.push("</ul>");
      inList = false;
    }
  };

  lines.forEach((rawLine) => {
    const trimmed = rawLine.trim();
    if (!trimmed) {
      closeList();
      return;
    }

    // Markdown headings (e.g., # Title, ## Title, ### Title)
    const headingMatch = trimmed.match(/^#{1,6}\s+(.+)$/);
    if (headingMatch) {
      closeList();
      parts.push(`<div class="ai-heading">${formatInlineSafe(headingMatch[1])}</div>`);
      return;
    }

    // Bullet list items (- item or * item)
    const bulletMatch = trimmed.match(/^[-*]\s+(.+)$/);
    if (bulletMatch) {
      if (!inList) {
        parts.push('<ul class="ai-bullets">');
        inList = true;
      }
      parts.push(`<li>${formatInlineSafe(bulletMatch[1])}</li>`);
      return;
    }

    closeList();
    parts.push(`<p class="ai-para">${formatInlineSafe(trimmed)}</p>`);
  });

  closeList();
  return parts.join("") || '<p class="ai-para">No response available.</p>';
}

function showToast(msg) {
  const el = document.getElementById("toast");
  el.textContent = msg;
  el.classList.remove("hidden");
  clearTimeout(showToast._timer);
  showToast._timer = setTimeout(() => el.classList.add("hidden"), 4000);
}

async function withButtonLoading(btn, fn) {
  if (!btn) return fn();
  const original = btn.innerHTML;
  btn.disabled = true;
  btn.innerHTML = `<span class="spinner"></span> Working...`;
  try {
    return await fn();
  } finally {
    btn.disabled = false;
    btn.innerHTML = original;
  }
}

function initialsFor(name) {
  return String(name || "AC")
    .split(/\s+/)
    .filter(Boolean)
    .slice(0, 2)
    .map((w) => w[0].toUpperCase())
    .join("") || "AC";
}

function formatDateShort(iso) {
  if (!iso) return "—";
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return String(iso).slice(0, 10);
  return d.toLocaleDateString(undefined, { month: "short", day: "numeric", year: "numeric" });
}

function switchAuthTab(tab) {
  document.querySelectorAll("[data-auth-tab]").forEach((b) => {
    b.classList.toggle("active", b.dataset.authTab === tab);
  });
  document.getElementById("login-form").classList.toggle("hidden", tab !== "login");
  document.getElementById("register-form").classList.toggle("hidden", tab !== "register");
}

function switchView(view) {
  state.currentView = view;
  document.querySelectorAll(".nav-item").forEach((b) => {
    b.classList.toggle("active", b.dataset.view === view);
  });
  document.querySelectorAll(".view-section").forEach((s) => s.classList.add("hidden"));
  document.getElementById(`view-${view}`).classList.remove("hidden");

  if (view === "dashboard") loadDashboard();
  if (view === "commitments") loadCommitmentsView();
  if (view === "ai") loadAiView();
  if (view === "integrations") loadIntegrationsView();
  if (view === "analytics") loadAnalyticsView();
  if (view === "settings") loadSettingsView();
}

function switchIntegrationsTab(tab) {
  state.integrationsTab = tab;
  document.querySelectorAll("#integrations-subtabs .subtab-btn").forEach((b) => {
    b.classList.toggle("active", b.dataset.intTab === tab);
  });
  document.getElementById("int-panel-emails").classList.toggle("hidden", tab !== "emails");
  document.getElementById("int-panel-meetings").classList.toggle("hidden", tab !== "meetings");
  if (tab === "emails") loadEmailsAndDrafts();
  if (tab === "meetings") loadMeetings();
}

function switchSettingsTab(tab) {
  state.settingsTab = tab;
  document.querySelectorAll("#settings-subtabs .subtab-btn").forEach((b) => {
    b.classList.toggle("active", b.dataset.setTab === tab);
  });
  document.getElementById("set-panel-workspace").classList.toggle("hidden", tab !== "workspace");
  document.getElementById("set-panel-team").classList.toggle("hidden", tab !== "team");
  loadSettingsAndMembers();
}

async function initSession() {
  try {
    const me = await api("/api/auth/me");
    enterApp(me);
  } catch {
    document.getElementById("auth-screen").classList.remove("hidden");
    document.getElementById("app-shell").classList.add("hidden");
  }
}

function enterApp(session) {
  state.user = session.user;
  state.company = session.company;
  document.getElementById("auth-screen").classList.add("hidden");
  document.getElementById("app-shell").classList.remove("hidden");

  const initials = initialsFor(session.company.name);
  document.getElementById("ws-avatar").textContent = initials;
  document.getElementById("topbar-avatar").textContent = initials;
  document.getElementById("ws-company-name").textContent = session.company.name;
  document.getElementById("ws-user-meta").textContent = `${session.user.name} · ${session.user.role}`;
  document.getElementById("welcome-company-name").textContent = session.company.name;

  const emailSenderInput = document.getElementById("email-sender-input");
  if (emailSenderInput && !emailSenderInput.value) emailSenderInput.value = session.user.email;
  const mDate = document.getElementById("meeting-date-input");
  if (mDate && !mDate.value) mDate.value = new Date().toISOString().slice(0, 10);

  switchView("dashboard");
}

/* ================= DASHBOARD ================= */
async function loadDashboard() {
  const [dash, aiHist] = await Promise.all([api("/api/dashboard"), api("/api/ai/history")]);
  state.dashboard = dash;
  state.commitments = dash.commitments || [];
  state.hindsight = dash.hindsight;
  state.aiHistory = aiHist.history || [];

  renderTopNotifications(dash.stats, dash.pending_drafts_count, dash.overdue || []);
  document.getElementById("getting-started-card").classList.toggle("hidden", (dash.commitments || []).length > 0);
  renderDashboardKpis(dash.stats, dash.commitments || []);
  renderCommitmentOverviewChart(dash.commitments || []);
  renderDashboardInsightsCard(dash.hindsight, dash.stats);
  renderRecentCommitments(dash.commitments || []);
  renderDashboardAiWidget();
}

function renderTopNotifications(stats, pendingDrafts, overdueItems) {
  const navOverdue = document.getElementById("nav-overdue-pill");
  navOverdue.textContent = stats.overdue;
  navOverdue.classList.toggle("hidden", stats.overdue === 0);

  const navDrafts = document.getElementById("nav-drafts-pill");
  navDrafts.textContent = pendingDrafts;
  navDrafts.classList.toggle("hidden", pendingDrafts === 0);

  const totalAlerts = stats.overdue + pendingDrafts;
  const bellBadge = document.getElementById("notif-count-badge");
  bellBadge.textContent = totalAlerts;
  bellBadge.classList.toggle("hidden", totalAlerts === 0);

  const pop = document.getElementById("notif-popover");
  const lines = [];
  if (stats.overdue > 0) {
    lines.push(`<div class="list-card" style="margin-bottom:8px;"><strong>${stats.overdue} Overdue Promise(s)</strong><div class="small-meta">${escapeHtml(overdueItems[0]?.promise || "Check your overdue list")}</div></div>`);
  }
  if (pendingDrafts > 0) {
    lines.push(`<div class="list-card"><strong>${pendingDrafts} Email Draft(s) Ready to Review</strong><div class="small-meta">Open Emails &amp; Meetings to approve before sending.</div></div>`);
  }
  if (!lines.length) {
    lines.push(`<div class="muted">Everything is on track. No alerts right now.</div>`);
  }
  pop.innerHTML = `<div style="font-weight:700;font-size:13.5px;margin-bottom:8px;">Alerts</div>${lines.join("")}`;
}

function renderDashboardKpis(stats, items) {
  const active = items.filter((c) => c.status === "pending" || c.status === "in_progress");
  const atRisk = active.filter((c) => !c.is_overdue && (c.risk_level === "high" || c.risk_level === "critical")).length;
  const onTrack = Math.max(stats.active - stats.overdue - atRisk + stats.fulfilled, 0);

  const cards = [
    {
      cls: "blue",
      stroke: "#3b82f6",
      num: stats.total,
      label: "Total Promises",
      trend: `${stats.on_time_rate}% delivered on time`,
      trendCls: "up",
      spark: "M2 28 L16 24 L28 25 L42 16 L58 18 L74 6",
      icon: `<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4"><polyline points="20 6 9 17 4 12"/></svg>`
    },
    {
      cls: "teal",
      stroke: "#10b981",
      num: onTrack,
      label: "On Track",
      trend: `${stats.fulfilled} completed`,
      trendCls: "up",
      spark: "M2 30 L18 24 L32 26 L48 16 L62 17 L74 8",
      icon: `<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><rect x="3" y="4" width="18" height="18" rx="2"/><line x1="16" y1="2" x2="16" y2="6"/><line x1="8" y1="2" x2="8" y2="6"/><line x1="3" y1="10" x2="21" y2="10"/></svg>`
    },
    {
      cls: "amber",
      stroke: "#f59e0b",
      num: atRisk,
      label: "May Slip",
      trend: `${stats.due_soon} due within 3 days`,
      trendCls: "warn",
      spark: "M2 30 L18 26 L34 22 L48 24 L62 13 L74 9",
      icon: `<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2"><path d="M10.29 3.86L1.82 18a2 2 0 0 0 1.71 3h16.94a2 2 0 0 0 1.71-3L13.71 3.86a2 2 0 0 0-3.42 0z"/><line x1="12" y1="9" x2="12" y2="13"/><line x1="12" y1="17" x2="12.01" y2="17"/></svg>`
    },
    {
      cls: "violet",
      stroke: "#8b5cf6",
      num: stats.overdue,
      label: "Overdue",
      trend: `${stats.missed} missed previously`,
      trendCls: "neutral",
      spark: "M2 29 L18 27 L34 21 L48 23 L62 14 L74 7",
      icon: `<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="10"/><polyline points="12 6 12 12 16 14"/></svg>`
    }
  ];

  document.getElementById("kpi-row-4").innerHTML = cards
    .map(
      (c) => `
    <div class="kpi-spark-card">
      <div class="kpi-left">
        <div class="kpi-circle-icon ${c.cls}">${c.icon}</div>
        <div>
          <div class="kpi-num">${escapeHtml(c.num)}</div>
          <div class="kpi-lbl">${escapeHtml(c.label)}</div>
          <div class="kpi-trend ${c.trendCls}">${escapeHtml(c.trend)}</div>
        </div>
      </div>
      <svg class="spark-svg" viewBox="0 0 76 36">
        <path d="${c.spark}" fill="none" stroke="${c.stroke}" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"/>
      </svg>
    </div>`
    )
    .join("");
}

function renderCommitmentOverviewChart(items) {
  const container = document.getElementById("commitment-overview-chart");
  const buckets = state.chartRange === "1Y" ? 6 : state.chartRange === "6M" ? 6 : state.chartRange === "3M" ? 5 : 5;
  const daysSpan = state.chartRange === "1Y" ? 365 : state.chartRange === "6M" ? 180 : state.chartRange === "3M" ? 90 : 28;

  const today = new Date();
  const labels = [];
  const seriesTotal = [];
  const seriesOnTrack = [];
  const seriesAtRisk = [];
  const seriesOverdue = [];

  for (let i = buckets - 1; i >= 0; i--) {
    const d = new Date(today.getTime() - Math.round((daysSpan / (buckets - 1)) * i) * 86400000);
    const iso = d.toISOString().slice(0, 10);
    labels.push(d.toLocaleDateString(undefined, { month: "short", day: "numeric" }));

    const upTo = items.filter((c) => (c.promised_at || c.created_at || "").slice(0, 10) <= iso);
    const ov = upTo.filter((c) => (c.status === "pending" || c.status === "in_progress") && c.deadline && c.deadline < iso).length;
    const risk = upTo.filter((c) => (c.status === "pending" || c.status === "in_progress") && (!c.deadline || c.deadline >= iso) && (c.risk_level === "high" || c.risk_level === "critical")).length;
    const total = upTo.length;
    const onTrack = Math.max(total - ov - risk, 0);

    seriesTotal.push(total);
    seriesOnTrack.push(onTrack);
    seriesAtRisk.push(risk);
    seriesOverdue.push(ov);
  }

  const maxY = Math.max(5, ...seriesTotal) * 1.15;
  const W = 540;
  const H = 165;
  const padL = 28;
  const padR = 14;
  const padT = 12;
  const padB = 26;
  const plotW = W - padL - padR;
  const plotH = H - padT - padB;

  const xFor = (idx) => padL + (idx / (buckets - 1)) * plotW;
  const yFor = (val) => padT + plotH - (val / maxY) * plotH;
  const buildPath = (arr) => arr.map((v, i) => `${i === 0 ? "M" : "L"} ${xFor(i).toFixed(1)} ${yFor(v).toFixed(1)}`).join(" ");
  const buildArea = (arr) => `${buildPath(arr)} L ${xFor(arr.length - 1).toFixed(1)} ${(padT + plotH).toFixed(1)} L ${xFor(0).toFixed(1)} ${(padT + plotH).toFixed(1)} Z`;
  const yTicks = [0, 0.25, 0.5, 0.75, 1].map((t) => Math.round(maxY * t));
  const drawDots = (arr, color) => arr.map((v, i) => `<circle cx="${xFor(i).toFixed(1)}" cy="${yFor(v).toFixed(1)}" r="3.4" fill="${color}" stroke="#081229" stroke-width="1.4"></circle>`).join("");

  container.innerHTML = `
    <svg class="overview-svg" viewBox="0 0 ${W} ${H}" preserveAspectRatio="none">
      <defs>
        <linearGradient id="areaBlue" x1="0" y1="0" x2="0" y2="1">
          <stop offset="0%" stop-color="#3b82f6" stop-opacity="0.22"/>
          <stop offset="100%" stop-color="#3b82f6" stop-opacity="0"/>
        </linearGradient>
        <linearGradient id="areaTeal" x1="0" y1="0" x2="0" y2="1">
          <stop offset="0%" stop-color="#10b981" stop-opacity="0.16"/>
          <stop offset="100%" stop-color="#10b981" stop-opacity="0"/>
        </linearGradient>
      </defs>
      ${yTicks
        .map((val) => {
          const y = yFor(val).toFixed(1);
          return `<line x1="${padL}" y1="${y}" x2="${W - padR}" y2="${y}" stroke="rgba(148,163,184,0.12)" stroke-width="1"/>
                  <text x="${padL - 8}" y="${Number(y) + 3}" text-anchor="end" font-size="10" fill="#64748b" class="tabular">${val}</text>`;
        })
        .join("")}
      <path d="${buildArea(seriesTotal)}" fill="url(#areaBlue)"/>
      <path d="${buildArea(seriesOnTrack)}" fill="url(#areaTeal)"/>
      <path d="${buildPath(seriesTotal)}" fill="none" stroke="#3b82f6" stroke-width="2.2"/>
      <path d="${buildPath(seriesOnTrack)}" fill="none" stroke="#10b981" stroke-width="2"/>
      <path d="${buildPath(seriesAtRisk)}" fill="none" stroke="#f59e0b" stroke-width="1.8"/>
      <path d="${buildPath(seriesOverdue)}" fill="none" stroke="#8b5cf6" stroke-width="1.8"/>
      ${drawDots(seriesTotal, "#60a5fa")}
      ${drawDots(seriesOnTrack, "#34d399")}
      ${drawDots(seriesAtRisk, "#fbbf24")}
      ${drawDots(seriesOverdue, "#a78bfa")}
      ${labels.map((lbl, i) => `<text x="${xFor(i).toFixed(1)}" y="${H - 5}" text-anchor="middle" font-size="10" fill="#64748b">${escapeHtml(lbl)}</text>`).join("")}
    </svg>
  `;
}

function renderDashboardInsightsCard(hindsight, stats) {
  const card = document.getElementById("dash-right-feature-card");
  const cats = (hindsight?.by_category || []).slice(0, 4);

  const bodyHtml = cats.length
    ? `<div class="insight-rows">
        ${cats
          .map((c) => {
            const color = c.on_time_rate >= 75 ? "#10b981" : c.on_time_rate >= 50 ? "#f59e0b" : "#ef4444";
            return `
            <div class="insight-bar-row">
              <div class="insight-bar-meta">
                <span>${escapeHtml(c.label)}${c.risk_flag ? ' <span style="color:#f87171">(Often Late)</span>' : ""}</span>
                <span class="tabular">${c.on_time_rate}% on time (${c.total})</span>
              </div>
              <div class="insight-bar-track">
                <div class="insight-bar-fill" style="width:${c.on_time_rate}%;background:${color}"></div>
              </div>
            </div>`;
          })
          .join("")}
      </div>`
    : `<div class="empty-state" style="padding:26px 10px;">Once you add or complete promises, you will see which types of work usually finish on time.</div>`;

  card.innerHTML = `
    <div class="insights-glow"></div>
    <div class="card-top-bar">
      <div class="card-title-icon">
        <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="#60a5fa" stroke-width="2"><circle cx="12" cy="12" r="10"/><polyline points="12 6 12 12 16 14"/></svg>
        <h2>Where Promises Often Slip</h2>
      </div>
      <button type="button" class="link-btn" onclick="switchView('analytics')">See Track Record &rarr;</button>
    </div>
    ${bodyHtml}
    <div style="margin-top:14px;display:flex;justify-content:space-between;align-items:center;font-size:12.5px;color:var(--muted);position:relative;z-index:1;">
      <span>Delivered on time: <strong style="color:#f8fafc">${stats.on_time_rate}%</strong></span>
      <button type="button" class="btn-glass-pill" onclick="openRiskCheckOnCommitments()">Check a Deadline</button>
    </div>
  `;
}

function renderRecentCommitments(items) {
  const tbody = document.getElementById("recent-commitments-tbody");
  const top = items.slice(0, 4);

  if (!top.length) {
    tbody.innerHTML = `<tr><td colspan="4" class="empty-state">No promises yet. Click Add a Promise at the top right to record your first one.</td></tr>`;
    return;
  }

  tbody.innerHTML = top
    .map((c, idx) => {
      let badgeLabel = "On Track";
      let badgeCls = "on_track";
      if (c.is_overdue) {
        badgeLabel = "Overdue";
        badgeCls = "overdue";
      } else if (c.status === "fulfilled") {
        badgeLabel = "Done On Time";
        badgeCls = "fulfilled";
      } else if (c.status === "fulfilled_late") {
        badgeLabel = "Done Late";
        badgeCls = "fulfilled_late";
      } else if (c.status === "missed") {
        badgeLabel = "Missed";
        badgeCls = "missed";
      } else if (c.risk_level === "high" || c.risk_level === "critical") {
        badgeLabel = "May Slip";
        badgeCls = "at_risk";
      }

      return `
      <tr style="cursor:pointer;" onclick="switchView('commitments')">
        <td>
          <div class="cust-cell">
            <span class="cust-badge c${idx % 3}">${escapeHtml(initialsFor(c.customer))}</span>
            <strong>${escapeHtml(c.customer)}</strong>
          </div>
        </td>
        <td>${escapeHtml(c.promise)}</td>
        <td class="tabular">${escapeHtml(c.deadline ? formatDateShort(c.deadline) : "No date set")}</td>
        <td><span class="badge badge-${badgeCls}">${badgeLabel}</span></td>
      </tr>`;
    })
    .join("");
}

function renderDashboardAiWidget() {
  const container = document.getElementById("dash-ai-messages");
  const latest = state.aiHistory[0];
  if (!latest) {
    container.innerHTML = `
      <div class="chat-bubble-ai">
        <p class="ai-para">Ask a question in plain English—for example, what is overdue, what is due this week, or what you promised a customer.</p>
      </div>`;
    return;
  }

  container.innerHTML = `
    <div class="chat-bubble-user">${escapeHtml(latest.question)}</div>
    <div class="chat-bubble-ai">${renderSafeAiHtml(latest.answer)}</div>
  `;
}

/* ================= COMMITMENTS & RISK ================= */
async function loadCommitmentsView() {
  const data = await api("/api/commitments");
  state.commitments = data.commitments || [];
  renderCommitmentsTable();
}

function openRiskCheckOnCommitments() {
  switchView("commitments");
  document.getElementById("risk-guardrail-panel").classList.remove("hidden");
}

function renderCommitmentsTable() {
  const search = document.getElementById("filter-search").value.trim().toLowerCase();
  const statusFilter = document.getElementById("filter-status").value;

  const filtered = state.commitments.filter((c) => {
    if (statusFilter === "overdue" && !c.is_overdue) return false;
    if (statusFilter !== "all" && statusFilter !== "overdue" && c.status !== statusFilter) return false;
    if (search) {
      const hay = `${c.promise} ${c.customer} ${c.owner} ${c.category}`.toLowerCase();
      if (!hay.includes(search)) return false;
    }
    return true;
  });

  document.getElementById("ledger-count-label").textContent = `Showing ${filtered.length} of ${state.commitments.length} promises`;
  const tbody = document.getElementById("commitments-tbody");
  if (!filtered.length) {
    tbody.innerHTML = `<tr><td colspan="8" class="empty-state">No promises match your search. Clear your filters or click Add a Promise.</td></tr>`;
    return;
  }

  const statusLabels = {
    pending: "Not Started",
    in_progress: "In Progress",
    fulfilled: "Done On Time",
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
