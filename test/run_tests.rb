#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "tmpdir"
require "webrick"
require "stringio"
require "date"
require_relative "../lib/server"

def assert(cond, msg)
  raise "Assertion failed: #{msg}" unless cond
end

def assert_eq(expected, actual, msg)
  raise "Assertion failed (#{msg}): expected #{expected.inspect}, got #{actual.inspect}" unless expected == actual
end

def request(app, method, path, body: nil, token: nil, headers: {})
  payload = ""
  req_headers = { "Host" => "127.0.0.1" }.merge(headers)
  req_headers["Authorization"] = "Bearer #{token}" if token

  if body.is_a?(Hash)
    payload = JSON.generate(body)
    req_headers["Content-Type"] ||= "application/json"
  elsif body.is_a?(String)
    payload = body
  end
  req_headers["Content-Length"] = payload.bytesize.to_s unless payload.empty?

  raw = +"#{method} #{path} HTTP/1.1\r\n"
  req_headers.each { |k, v| raw << "#{k}: #{v}\r\n" }
  raw << "\r\n"
  raw << payload

  req = WEBrick::HTTPRequest.new(WEBrick::Config::HTTP)
  req.parse(StringIO.new(raw))
  res = WEBrick::HTTPResponse.new(WEBrick::Config::HTTP)

  app.handle_request(req, res)
  parsed = JSON.parse(res.body.to_s) rescue { "raw" => res.body.to_s }
  [res.status.to_i, parsed]
end

Dir.mktmpdir("pactum_test_") do |tmp|
  db_path = File.join(tmp, "test.sqlite3")
  uploads_dir = File.join(tmp, "uploads")
  public_dir = File.expand_path("../public", __dir__)

  app = PromiseLedger::App.new(db_path: db_path, uploads_dir: uploads_dir, public_dir: public_dir)

  puts "1. Testing Health Endpoint & Static Assets..."
  code, body = request(app, "GET", "/api/health")
  assert_eq(200, code, "health status")
  assert_eq("Pactum", body["service"], "service name")

  ["/", "/styles.css", "/app.js"].each do |asset|
    c, _ = request(app, "GET", asset)
    assert_eq(200, c, "static asset #{asset}")
  end

  puts "2. Testing Company Registration, Login & Workspace Isolation..."
  code, reg_a = request(app, "POST", "/api/auth/register", body: {
    company_name: "Alpha Robotics",
    industry: "Automation",
    admin_name: "Alice Mercer",
    email: "alice@alpharobotics.com",
    password: "password123"
  })
  assert_eq(201, code, "register Alpha")
  token_a = reg_a["token"]
  assert(token_a && !token_a.empty?, "token A present")

  code, reg_b = request(app, "POST", "/api/auth/register", body: {
    company_name: "Beta Logistics",
    industry: "Supply Chain",
    admin_name: "Bob Stone",
    email: "bob@betalogistics.com",
    password: "password456"
  })
  assert_eq(201, code, "register Beta")
  token_b = reg_b["token"]

  code, login_a = request(app, "POST", "/api/auth/login", body: {
    email: "alice@alpharobotics.com",
    password: "password123"
  })
  assert_eq(200, code, "login Alpha")
  assert_eq("Alpha Robotics", login_a.dig("company", "name"), "company name")

  code, _ = request(app, "POST", "/api/workspace/members", token: token_a, body: {
    name: "Priya Nair", email: "priya@alpharobotics.com", password: "memberpass99", role: "member"
  })
  assert_eq(201, code, "add member")

  code, mem_login = request(app, "POST", "/api/auth/login", body: {
    email: "priya@alpharobotics.com", password: "memberpass99"
  })
  assert_eq(200, code, "member login")
  code, _ = request(app, "POST", "/api/workspace/members", token: mem_login["token"], body: {
    name: "Unauthorized", email: "x@alpharobotics.com", password: "password123"
  })
  assert_eq(400, code, "non-admin member add blocked")

  puts "3. Testing Authorized Email Integration & Extraction (Unlocked for All)..."
  code, _ = request(app, "POST", "/api/emails/ingest", token: token_a, body: {
    sender: "stranger@untrusted.org",
    recipients: "other@external.org",
    subject: "Promise",
    body: "I will deliver something tomorrow."
  })
  assert_eq(403, code, "unauthorized sender blocked")

  target_date = (Date.today + 4).iso8601
  code, email_res = request(app, "POST", "/api/emails/ingest", token: token_a, body: {
    sender: "alice@alpharobotics.com",
    recipients: "cto@globex.io",
    subject: "Re: Globex Integration Timeline",
    body: "Hi team, Priya will deliver the custom NetSuite connector for Globex by #{target_date}. I will also send the SOC 2 audit report tomorrow."
  })
  assert_eq(201, code, "authorized email ingest")
  assert(email_res["extracted_commitments"].length >= 2, "extracted >=2 promises from email")
  assert_eq("Globex", email_res["extracted_commitments"].first["customer"], "customer extracted")
  assert_eq("Priya Nair", email_res["extracted_commitments"].first["owner"], "owner extracted")
  assert_eq(target_date, email_res["extracted_commitments"].first["deadline"], "deadline extracted")

  puts "4. Testing Meeting Transcript & Recording Uploads (Unlocked for All)..."
  boundary = "----TestBoundary123"
  vtt_content = "WEBVTT\n\n00:00:01.000 --> 00:00:05.000\nPriya Nair: I will fix the webhook retry bug for Acme Corp by #{(Date.today + 2).iso8601}.\n"
  mp_body = +""
  mp_body << "--#{boundary}\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\nAcme Sync\r\n"
  mp_body << "--#{boundary}\r\nContent-Disposition: form-data; name=\"meeting_date\"\r\n\r\n#{Date.today.iso8601}\r\n"
  mp_body << "--#{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"sync.vtt\"\r\nContent-Type: text/vtt\r\n\r\n#{vtt_content}\r\n"
  mp_body << "--#{boundary}--\r\n"

  code, mtg_res = request(app, "POST", "/api/meetings/upload", token: token_a, body: mp_body, headers: { "Content-Type" => "multipart/form-data; boundary=#{boundary}" })
  assert_eq(201, code, "meeting vtt upload")
  assert_eq(1, mtg_res["extracted_commitments"].length, "extracted 1 promise from transcript")

  rec_body = +""
  rec_body << "--#{boundary}\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\nRecorded Call\r\n"
  rec_body << "--#{boundary}\r\nContent-Disposition: form-data; name=\"transcript\"\r\n\r\nAlice Mercer: I will deliver the onboarding training for Meridian by Friday.\r\n"
  rec_body << "--#{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"call.mp3\"\r\nContent-Type: audio/mpeg\r\n\r\nFAKE_MP3\r\n"
  rec_body << "--#{boundary}--\r\n"

  code, rec_res = request(app, "POST", "/api/meetings/upload", token: token_a, body: rec_body, headers: { "Content-Type" => "multipart/form-data; boundary=#{boundary}" })
  assert_eq(201, code, "recording upload unlocked")
  assert_eq("recording", rec_res.dig("meeting", "source_type"), "recording stored")

  puts "5. Testing Unlimited Commitments, Overdue Detection & Tenant Isolation..."
  12.times do |i|
    code, _ = request(app, "POST", "/api/commitments", token: token_a, body: {
      promise: "Commitment #{i + 1}", customer: "Acme Corp", owner: "Alice Mercer", deadline: (Date.today + 3).iso8601
    })
    assert_eq(201, code, "unlimited commitment #{i + 1}")
  end

  code, ov_res = request(app, "POST", "/api/commitments", token: token_a, body: {
    promise: "Deliver custom SAP ERP sync",
    customer: "Acme Corp",
    owner: "Alice Mercer",
    promised_at: (Date.today - 5).iso8601,
    deadline: (Date.today - 3).iso8601,
    category: "custom_integration"
  })
  assert_eq(201, code, "create overdue commitment")
  ov_id = ov_res.dig("commitment", "id")

  code, dash_a = request(app, "GET", "/api/dashboard", token: token_a)
  assert_eq(200, code, "dashboard Alpha")
  assert(dash_a.dig("stats", "overdue") >= 1, "overdue detected")

  code, dash_b = request(app, "GET", "/api/dashboard", token: token_b)
  assert_eq(0, dash_b.dig("stats", "total"), "Beta isolated")
  code, _ = request(app, "PATCH", "/api/commitments/#{ov_id}", token: token_b, body: { status: "fulfilled" })
  assert_eq(404, code, "Beta cannot mutate Alpha commitment")

  puts "6. Testing Full Hindsight Memory, Customer Intelligence & Risk Predictions..."
  [
    { promise: "Custom Salesforce integration", status: "missed", p: -20, d: -18 },
    { promise: "Custom Workday SCIM sync", status: "fulfilled_late", p: -15, d: -12, f: -5 },
    { promise: "Custom Netsuite webhook", status: "missed", p: -14, d: -10 },
    { promise: "Custom Okta SCIM bridge", status: "fulfilled_late", p: -12, d: -9, f: -4 },
    { promise: "SOC 2 pen test report", status: "fulfilled", p: -10, d: -5, f: -6 },
    { promise: "QBR metrics export", status: "fulfilled", p: -8, d: -3, f: -4 }
  ].each do |item|
    code, _ = request(app, "POST", "/api/commitments", token: token_a, body: {
      promise: item[:promise], customer: "Acme Corp", owner: "Alice Mercer",
      promised_at: (Date.today + item[:p]).iso8601, deadline: (Date.today + item[:d]).iso8601,
      category: item[:promise].include?("Custom") ? "custom_integration" : "report",
      status: item[:status], fulfilled_at: item[:f] ? (Date.today + item[:f]).iso8601 : nil
    })
    assert_eq(201, code, "seed #{item[:promise]}")
  end

  code, hind = request(app, "GET", "/api/hindsight", token: token_a)
  assert_eq(200, code, "full hindsight")
  assert(hind["memories"].length >= 6, "full hindsight memories returned without 5-item cap")
  assert(hind["by_customer"].any? { |c| c["customer"] == "Acme Corp" }, "customer intelligence included")

  code, cust_intel = request(app, "GET", "/api/analytics/customers", token: token_a)
  assert_eq(200, code, "customer analytics endpoint")
  assert(cust_intel["customers"].any?, "customers populated")

  code, risk_res = request(app, "POST", "/api/risk-check", token: token_a, body: {
    promise: "We will build a custom HubSpot API integration for Acme Corp within 2 days",
    owner: "Alice Mercer", customer: "Acme Corp"
  })
  assert_eq(200, code, "risk check")
  assert_eq(true, risk_res.dig("risk", "should_warn"), "risk warning triggered")

  puts "7. Testing Unlimited AI Question API & Clean Output (No Raw #)..."
  8.times do |i|
    code, ai_res = request(app, "POST", "/api/ai/ask", token: token_a, body: {
      question: i == 0 ? "What promises does our company historically struggle to fulfil?" : "What did we promise Acme Corp?"
    })
    assert_eq(200, code, "unlimited AI ask #{i + 1}")
    assert(!ai_res["answer"].include?("#"), "AI answer contains no raw # characters")
  end

  puts "8. Testing Approval-Gated Follow-Up Email Generation & Sending..."
  code, draft_res = request(app, "POST", "/api/emails/drafts", token: token_a, body: {
    commitment_id: ov_id, purpose: "overdue_apology", to_email: "ops@acmecorp.com"
  })
  assert_eq(201, code, "generate draft")
  assert_eq("pending_approval", draft_res.dig("draft", "status"), "draft requires explicit approval")

  code, sent_res = request(app, "POST", "/api/emails/drafts/#{draft_res.dig('draft', 'id')}/approve-and-send", token: token_a, body: {
    subject: "Approved Update: SAP ERP Sync", body: "Updated approved message body."
  })
  assert_eq(200, code, "approve and send draft")
  assert_eq("approved_sent", sent_res.dig("draft", "status"), "draft marked approved_sent")
  assert_eq("Alice Mercer", sent_res.dig("draft", "approved_by_name"), "approver recorded")

  puts "\nALL PACTUM UNLOCKED TESTS PASSED!"
end
