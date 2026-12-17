# frozen_string_literal: true

require "webrick"
require "json"
require "time"
require_relative "db"
require_relative "auth"
require_relative "llm"
require_relative "extractor"
require_relative "hindsight"
require_relative "commitment_service"
require_relative "email_service"
require_relative "meeting_service"
require_relative "qa_engine"
require_relative "demo_seeder"

module PromiseLedger
  class App
    attr_reader :db, :auth, :hindsight, :commitments, :emails, :meetings, :qa, :seeder

    def initialize(db_path:, uploads_dir:, public_dir:)
      @db = DB.new(db_path)
      @auth = AuthService.new(@db)
      @hindsight = HindsightEngine.new(@db)
      @extractor = CommitmentExtractor.new
      @commitments = CommitmentService.new(@db, extractor: @extractor, hindsight: @hindsight)
      @emails = EmailService.new(@db, extractor: @extractor, commitment_service: @commitments)
      @meetings = MeetingService.new(@db, uploads_dir: uploads_dir, extractor: @extractor, commitment_service: @commitments)
      @qa = QAEngine.new(@db, commitment_service: @commitments, hindsight: @hindsight)
      @seeder = DemoSeeder.new(
        db: @db,
        commitment_service: @commitments,
        email_service: @emails,
        meeting_service: @meetings,
        hindsight: @hindsight
      )
      @uploads_dir = uploads_dir
      @public_dir = public_dir
    end

    def handle_request(req, res)
      set_cors_headers(res)
      if req.request_method == "OPTIONS"
        res.status = 204
        return
      end

      path = req.path
      method = req.request_method

      if path.start_with?("/api/")
        route_api(method, path, req, res)
      else
        serve_static(path, res)
      end
    rescue AuthError => e
      json_response(res, 400, { error: e.message })
    rescue EmailAuthorizationError => e
      json_response(res, 403, { error: e.message })
    rescue ArgumentError => e
      json_response(res, 400, { error: e.message })
    rescue StandardError => e
      warn "[ServerError] #{e.class}: #{e.message}\n#{e.backtrace.first(5).join("\n")}"
      json_response(res, 500, { error: "Internal server error: #{e.message}" })
    end

    private

    def route_api(method, path, req, res)
      # Public endpoints
      if method == "GET" && path == "/api/health"
        return json_response(res, 200, { ok: true, service: "Pactum", time: Time.now.utc.iso8601 })
      end

      if method == "POST" && path == "/api/auth/register"
        body = parse_json_body(req)
        session = @auth.register_company(
          company_name: body["company_name"],
          industry: body["industry"],
          admin_name: body["admin_name"],
          email: body["email"],
          password: body["password"]
        )
        if body["seed_demo"]
          @seeder.seed_company!(
            company_id: session[:company][:id],
            user_id: session[:user][:id],
            owner_name: session[:user][:name],
            owner_email: session[:user][:email]
          )
        end
        set_session_cookie(res, session[:token])
        return json_response(res, 201, session)
      end

      if method == "POST" && path == "/api/auth/login"
        body = parse_json_body(req)
        session = @auth.login(email: body["email"], password: body["password"])
        set_session_cookie(res, session[:token])
        return json_response(res, 200, session)
      end

      if method == "POST" && path == "/api/auth/logout"
        token = extract_token(req)
        @auth.logout(token)
        clear_session_cookie(res)
        return json_response(res, 200, { ok: true })
      end

      # Authenticated workspace endpoints
      ctx = authenticate_request(req)
      return json_response(res, 401, { error: "Authentication required" }) unless ctx

      cid = ctx[:company][:id]
      uid = ctx[:user][:id]

      case [method, path]
      when ["GET", "/api/auth/me"]
        json_response(res, 200, ctx)

      when ["GET", "/api/workspace/members"]
        json_response(res, 200, { members: @auth.list_members(company_id: cid) })

      when ["POST", "/api/workspace/members"]
        body = parse_json_body(req)
        member = @auth.add_member(
          company_id: cid,
          requester_role: ctx[:user][:role],
          name: body["name"],
          email: body["email"],
          password: body["password"],
          role: body["role"] || "member"
        )
        json_response(res, 201, { member: member })

      when ["GET", "/api/workspace/settings"]
        settings = get_masked_settings(cid)
        json_response(res, 200, { settings: settings })

      when ["PUT", "/api/workspace/settings"]
        body = parse_json_body(req)
        settings = update_settings(cid, body)
        json_response(res, 200, { settings: settings })

      when ["POST", "/api/workspace/seed-demo"]
        @seeder.seed_company!(
          company_id: cid,
          user_id: uid,
          owner_name: ctx[:user][:name],
          owner_email: ctx[:user][:email]
        )
        json_response(res, 200, { ok: true, message: "Sample commitments, emails, meetings, hindsight history, and follow-up draft loaded." })

      when ["GET", "/api/dashboard"]
        stats = @commitments.dashboard_stats(company_id: cid)
        items = @commitments.list(company_id: cid)
        overdue = items.select { |c| c["is_overdue"] }
        patterns = @hindsight.summarize_patterns(cid)
        pending_drafts = @db.query_one(
          "SELECT COUNT(*) AS cnt FROM email_drafts WHERE company_id = :cid AND status = 'pending_approval'",
          cid: cid
        )["cnt"].to_i
        json_response(res, 200, {
          stats: stats,
          commitments: items,
          overdue: overdue,
          hindsight: patterns,
          pending_drafts_count: pending_drafts
        })

      when ["GET", "/api/commitments"]
        q = req.query
        items = @commitments.list(
          company_id: cid,
          status: q["status"],
          owner: q["owner"],
          customer: q["customer"],
          overdue_only: q["overdue_only"] == "true",
          search: q["search"]
        )
        json_response(res, 200, { commitments: items })

      when ["POST", "/api/commitments"]
        body = parse_json_body(req)
        res_data = @commitments.create(company_id: cid, attrs: body)
        json_response(res, 201, res_data)

      when ["GET", "/api/emails"]
        json_response(res, 200, { emails: @emails.list_emails(company_id: cid) })

      when ["POST", "/api/emails/ingest"]
        body = parse_json_body(req)
        extractor = extractor_for(cid)
        svc = EmailService.new(@db, extractor: extractor, commitment_service: CommitmentService.new(@db, extractor: extractor, hindsight: @hindsight))
        res_data = svc.ingest_email(
          company_id: cid,
          sender: body["sender"],
          recipients: body["recipients"],
          subject: body["subject"],
          body: body["body"],
          received_at: body["received_at"],
          direction: body["direction"] || "inbound"
        )
        json_response(res, 201, res_data)

      when ["POST", "/api/emails/sync"]
        extractor = extractor_for(cid)
        svc = EmailService.new(@db, extractor: extractor, commitment_service: CommitmentService.new(@db, extractor: extractor, hindsight: @hindsight))
        res_data = svc.sync_authorized_inbox(company_id: cid)
        json_response(res, 200, res_data)

      when ["GET", "/api/meetings"]
        json_response(res, 200, { meetings: @meetings.list_meetings(company_id: cid) })

      when ["POST", "/api/meetings/upload"]
        extractor = extractor_for(cid)
        svc = MeetingService.new(
          @db,
          uploads_dir: @uploads_dir,
          extractor: extractor,
          commitment_service: CommitmentService.new(@db, extractor: extractor, hindsight: @hindsight)
        )
        ct = req["content-type"].to_s
        if ct.include?("multipart/form-data")
          q = req.query
          file_field = q["file"]
          file_info = if file_field.respond_to?(:filename) && !file_field.filename.to_s.empty?
                        {
                          filename: file_field.filename.to_s,
                          content_type: file_field["content-type"].to_s,
                          data: file_field.to_s
                        }
                      end
          res_data = svc.ingest_meeting(
            company_id: cid,
            user_id: uid,
            title: q["title"].to_s,
            meeting_date: q["meeting_date"].to_s,
            participants: q["participants"].to_s,
            transcript: q["transcript"].to_s,
            file_info: file_info
          )
        else
          body = parse_json_body(req)
          res_data = svc.ingest_meeting(
            company_id: cid,
            user_id: uid,
            title: body["title"],
            meeting_date: body["meeting_date"],
            participants: body["participants"],
            transcript: body["transcript"]
          )
        end
        json_response(res, 201, res_data)

      when ["GET", "/api/hindsight"]
        json_response(res, 200, @hindsight.summarize_patterns(cid))

      when ["GET", "/api/analytics/customers"]
        patterns = @hindsight.summarize_patterns(cid)
        json_response(res, 200, {
          customers: patterns[:by_customer],
          categories: patterns[:by_category],
          summary: patterns[:summary]
        })

      when ["POST", "/api/risk-check"]
        body = parse_json_body(req)
        draft_text = body["promise"].to_s.strip
        raise ArgumentError, "Promise text is required for risk check" if draft_text.empty?

        parsed = @extractor.analyze_draft_promise(
          text: draft_text,
          customer: body["customer"],
          owner: body["owner"],
          deadline: body["deadline"]
        )
        cat = body["category"].to_s.strip.empty? ? parsed[:category] : body["category"].to_s.strip
        risk = @hindsight.assess_risk(
          company_id: cid,
          category: cat,
          owner: parsed[:owner],
          customer: parsed[:customer],
          deadline: parsed[:deadline],
          promised_at: parsed[:promised_at],
          promise_text: draft_text
        )
        json_response(res, 200, { parsed: parsed.merge(category: cat), risk: risk })

      when ["GET", "/api/ai/history"]
        json_response(res, 200, { history: @qa.history(company_id: cid) })

      when ["POST", "/api/ai/ask"]
        body = parse_json_body(req)
        llm = llm_for(cid)
        res_data = @qa.ask(company_id: cid, user_id: uid, question: body["question"], llm_client: llm)
        json_response(res, 200, res_data)

      when ["GET", "/api/emails/drafts"]
        json_response(res, 200, { drafts: @emails.list_drafts(company_id: cid) })

      when ["POST", "/api/emails/drafts"]
        body = parse_json_body(req)
        llm = llm_for(cid)
        draft = @emails.generate_followup_draft(
          company_id: cid,
          commitment_id: body["commitment_id"].to_i,
          user_id: uid,
          purpose: body["purpose"] || "auto",
          tone: body["tone"] || "professional",
          to_email: body["to_email"],
          custom_instructions: body["custom_instructions"].to_s,
          llm_client: llm
        )
        json_response(res, 201, { draft: draft })

      else
        if method == "PATCH" && (m = path.match(%r{\A/api/commitments/(\d+)\z}))
          body = parse_json_body(req)
          updated = @commitments.update(company_id: cid, id: m[1].to_i, attrs: body)
          return json_response(res, 404, { error: "Commitment not found" }) unless updated

          return json_response(res, 200, { commitment: updated })
        end

        if method == "POST" && (m = path.match(%r{\A/api/emails/drafts/(\d+)/approve-and-send\z}))
          body = parse_json_body(req)
          draft = @emails.approve_and_send(
            company_id: cid,
            draft_id: m[1].to_i,
            approver_user_id: uid,
            edited_subject: body["subject"],
            edited_body: body["body"],
            edited_to_email: body["to_email"]
          )
          return json_response(res, 404, { error: "Draft not found" }) unless draft

          return json_response(res, 200, { draft: draft })
        end

        if method == "POST" && (m = path.match(%r{\A/api/emails/drafts/(\d+)/reject\z}))
          draft = @emails.reject_draft(company_id: cid, draft_id: m[1].to_i)
          return json_response(res, 404, { error: "Draft not found" }) unless draft

          return json_response(res, 200, { draft: draft })
        end

        json_response(res, 404, { error: "Not found: #{method} #{path}" })
      end
    end

    def authenticate_request(req)
      token = extract_token(req)
      @auth.authenticate(token)
    end

    def extract_token(req)
      auth_header = req["authorization"].to_s
      if auth_header.start_with?("Bearer ")
        return auth_header.sub(/\ABearer\s+/, "").strip
      end

      cookie = req.cookies.find { |c| c.name == "pl_session" }
      cookie&.value
    end

    def set_session_cookie(res, token)
      res["Set-Cookie"] = "pl_session=#{token}; Path=/; HttpOnly; SameSite=Lax"
    end

    def clear_session_cookie(res)
      res["Set-Cookie"] = "pl_session=; Path=/; Max-Age=0; HttpOnly; SameSite=Lax"
    end

    def llm_for(company_id)
      settings = @db.query_one("SELECT * FROM workspace_settings WHERE company_id = :cid", cid: company_id) || {}
      LLMClient.new(settings)
    end

    def extractor_for(company_id)
      CommitmentExtractor.new(llm_client: llm_for(company_id))
    end

    def get_masked_settings(company_id)
      row = @db.query_one("SELECT * FROM workspace_settings WHERE company_id = :cid", cid: company_id)
      return {} unless row

      addrs = JSON.parse(row["authorized_addresses"] || "[]") rescue []
      {
        "llm_provider" => row["llm_provider"],
        "llm_model" => row["llm_model"],
        "has_llm_api_key" => !row["llm_api_key"].to_s.strip.empty?,
        "email_provider" => row["email_provider"],
        "imap_host" => row["imap_host"],
        "imap_port" => row["imap_port"],
        "smtp_host" => row["smtp_host"],
        "smtp_port" => row["smtp_port"],
        "email_username" => row["email_username"],
        "has_email_password" => !row["email_password"].to_s.strip.empty?,
        "authorized_addresses" => addrs
      }
    end

    def update_settings(company_id, body)
      existing = @db.query_one("SELECT * FROM workspace_settings WHERE company_id = :cid", cid: company_id) || {}
      llm_provider = body.key?("llm_provider") ? body["llm_provider"].to_s : existing["llm_provider"]
      llm_api_key = body["llm_api_key"].to_s.strip.empty? ? existing["llm_api_key"].to_s : body["llm_api_key"].to_s.strip
      llm_model = body.key?("llm_model") ? body["llm_model"].to_s.strip : existing["llm_model"].to_s
      email_provider = body.key?("email_provider") ? body["email_provider"].to_s : existing["email_provider"]
      imap_host = body.key?("imap_host") ? body["imap_host"].to_s.strip : existing["imap_host"].to_s
      imap_port = body.key?("imap_port") ? body["imap_port"].to_i : (existing["imap_port"] || 993)
      smtp_host = body.key?("smtp_host") ? body["smtp_host"].to_s.strip : existing["smtp_host"].to_s
      smtp_port = body.key?("smtp_port") ? body["smtp_port"].to_i : (existing["smtp_port"] || 587)
      email_username = body.key?("email_username") ? body["email_username"].to_s.strip : existing["email_username"].to_s
      email_password = body["email_password"].to_s.strip.empty? ? existing["email_password"].to_s : body["email_password"].to_s

      addrs = if body.key?("authorized_addresses")
                raw = body["authorized_addresses"]
                arr = raw.is_a?(Array) ? raw : raw.to_s.split(/[,\n]/)
                JSON.generate(arr.map(&:to_s).map(&:strip).reject(&:empty?).uniq)
              else
                existing["authorized_addresses"] || "[]"
              end

      now = Time.now.utc.iso8601
      @db.execute(<<~SQL, cid: company_id, lp: llm_provider, lk: llm_api_key, lm: llm_model, ep: email_provider, ih: imap_host, ip: imap_port, sh: smtp_host, sp: smtp_port, eu: email_username, epw: email_password, aa: addrs, now: now)
        UPDATE workspace_settings
        SET llm_provider = :lp, llm_api_key = :lk, llm_model = :lm,
            email_provider = :ep, imap_host = :ih, imap_port = :ip,
            smtp_host = :sh, smtp_port = :sp, email_username = :eu, email_password = :epw,
            authorized_addresses = :aa, updated_at = :now
        WHERE company_id = :cid
      SQL

      get_masked_settings(company_id)
    end

    def parse_json_body(req)
      raw = req.body.to_s.strip
      return {} if raw.empty?

      JSON.parse(raw)
    rescue JSON::ParserError
      raise ArgumentError, "Invalid JSON request body"
    end

    def json_response(res, status, payload)
      res.status = status
      res["Content-Type"] = "application/json; charset=utf-8"
      res["Cache-Control"] = "no-store"
      res.body = JSON.generate(payload)
    end

    def set_cors_headers(res)
      res["Access-Control-Allow-Origin"] = "*"
      res["Access-Control-Allow-Methods"] = "GET, POST, PATCH, PUT, DELETE, OPTIONS"
      res["Access-Control-Allow-Headers"] = "Content-Type, Authorization"
    end

    def serve_static(path, res)
      rel = path == "/" ? "index.html" : path.sub(%r{\A/+}, "")
      safe_path = File.expand_path(rel, @public_dir)
      unless safe_path.start_with?(File.expand_path(@public_dir)) && File.file?(safe_path)
        safe_path = File.join(@public_dir, "index.html")
      end

      ext = File.extname(safe_path).downcase
      res["Content-Type"] = case ext
                            when ".html" then "text/html; charset=utf-8"
                            when ".css" then "text/css; charset=utf-8"
                            when ".js" then "application/javascript; charset=utf-8"
                            when ".svg" then "image/svg+xml"
                            when ".json" then "application/json"
                            else "application/octet-stream"
                            end
      res.status = 200
      res.body = File.binread(safe_path)
    end
  end
end
