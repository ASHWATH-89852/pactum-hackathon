# frozen_string_literal: true

require "date"

module PromiseLedger
  class CommitmentExtractor
    CATEGORIES = {
      "custom_integration" => /\b(sso|saml|oauth|scim|webhook|api\s+integration|custom\s+integration|erp|salesforce|netsuite|connector|sync|migration)\b/i,
      "security_audit" => /\b(soc\s*2|iso\s*27001|pen\s*test|pentest|security\s+(?:review|audit|questionnaire|report)|gdpr|hipaa|dpa|compliance)\b/i,
      "bugfix" => /\b(bug|fix|patch|hotfix|regression|crash|error|broken|issue|outage|incident|resolve)\b/i,
      "feature" => /\b(feature|export|dashboard|workflow|module|dark\s+mode|bulk\s+upload|role\s+permission|roadmap|prototype|build)\b/i,
      "pricing_discount" => /\b(discount|pricing|quote|proposal|renewal\s+rate|credit|refund|waive|enterprise\s+tier)\b/i,
      "sla_response" => /\b(sla|uptime|response\s+time|dedicated\s+support|escalation|24\/7|latency)\b/i,
      "onboarding" => /\b(onboard|training|workshop|kickoff|setup|enablement|walkthrough|demo)\b/i,
      "report" => /\b(report|deck|summary|analytics|audit\s+log|export|metrics|qbr|spreadsheet|csv|pdf)\b/i,
      "contract" => /\b(contract|msa|sow|redline|legal|nda|order\s+form|agreement|terms)\b/i
    }.freeze

    PROMISE_PATTERNS = [
      /\b(?:i|we)(?:'ll|\s+will|\s+can|\s+shall)\s+(?:make\s+sure\s+to\s+|ensure\s+we\s+|definitely\s+|gladly\s+)?(.+)/i,
      /\b(?:we\s+commit\s+to|we\s+promise\s+to|i\s+promise\s+to|committed\s+to|guaranteed\s+to|agree(?:d)?\s+to)\s+(.+)/i,
      /\b(?:action\s+item|commitment|promise|todo|deliverable)\s*[:\-]\s*(.+)/i,
      /\b([A-Z][a-z]+(?:\s+[A-Z][a-z]+)?)\s+(?:will|is\s+going\s+to|shall|to)\s+(?:deliver|send|ship|fix|provide|share|complete|prepare|deploy|configure|schedule|resolve|follow\s+up|get\s+back)(.+)/
    ].freeze

    WEEKDAYS = {
      "sunday" => 0, "sun" => 0,
      "monday" => 1, "mon" => 1,
      "tuesday" => 2, "tue" => 2, "tues" => 2,
      "wednesday" => 3, "wed" => 3,
      "thursday" => 4, "thu" => 4, "thurs" => 4,
      "friday" => 5, "fri" => 5,
      "saturday" => 6, "sat" => 6
    }.freeze

    MONTHS = {
      "jan" => 1, "january" => 1, "feb" => 2, "february" => 2,
      "mar" => 3, "march" => 3, "apr" => 4, "april" => 4,
      "may" => 5, "jun" => 6, "june" => 6, "jul" => 7, "july" => 7,
      "aug" => 8, "august" => 8, "sep" => 9, "sept" => 9, "september" => 9,
      "oct" => 10, "october" => 10, "nov" => 11, "november" => 11,
      "dec" => 12, "december" => 12
    }.freeze

    def initialize(llm_client: nil)
      @llm = llm_client
    end

    def extract_from_email(subject:, body:, sender:, recipients:, received_at:, team_members: [])
      ref_date = parse_ref_date(received_at)
      default_customer = infer_customer_from_email(sender: sender, recipients: recipients, subject: subject, body: body)
      default_owner = infer_person_name(sender, team_members)

      if @llm&.enabled?
        llm_items = extract_via_llm(
          source_type: "email",
          context: "Subject: #{subject}\nFrom: #{sender}\nTo: #{recipients}\nDate: #{ref_date}\n\n#{body}",
          ref_date: ref_date,
          default_customer: default_customer,
          default_owner: default_owner
        )
        return llm_items if llm_items && !llm_items.empty?
      end

      text = "#{subject}. #{body}"
      items = extract_sentences(text, ref_date: ref_date, default_customer: default_customer, default_owner: default_owner, team_members: team_members)
      deduplicate(items)
    end

    def extract_from_transcript(title:, transcript:, meeting_date:, participants: [], team_members: [])
      ref_date = parse_ref_date(meeting_date)
      default_customer = infer_customer_from_meeting(title: title, participants: participants, transcript: transcript)
      default_owner = team_members.first&.dig("name") || "Team Owner"

      if @llm&.enabled?
        llm_items = extract_via_llm(
          source_type: "meeting",
          context: "Meeting: #{title}\nDate: #{ref_date}\nParticipants: #{participants.join(', ')}\n\n#{transcript}",
          ref_date: ref_date,
          default_customer: default_customer,
          default_owner: default_owner
        )
        return llm_items if llm_items && !llm_items.empty?
      end

      items = []
      lines = transcript.to_s.split(/\r?\n/)
      current_speaker = nil

      lines.each do |raw_line|
        line = raw_line.strip
        next if line.empty?
        # Skip WebVTT / SRT sequence numbers and timestamp lines
        next if line.match?(/\AWEBVTT/i) || line.match?(/\A\d+\z/) || line.match?(/\A\d{2}:\d{2}(?::\d{2})?[.,]\d{3}\s*-->/)

        speaker = current_speaker
        utterance = line

        if (m = line.match(/\A(?:\[\d{1,2}:\d{2}(?::\d{2})?\]\s*)?([A-Za-z][A-Za-z0-9 ._-]{1,35}?)\s*:\s+(.+)\z/))
          candidate_speaker = m[1].strip
          unless %w[action\ item commitment promise todo deadline owner note summary].include?(candidate_speaker.downcase)
            speaker = candidate_speaker
            current_speaker = speaker
            utterance = m[2].strip
          end
        end

        line_owner = resolve_owner_for_speaker(speaker, team_members) || default_owner
        extracted = extract_sentences(
          utterance,
          ref_date: ref_date,
          default_customer: default_customer,
          default_owner: line_owner,
          team_members: team_members
        )
        items.concat(extracted)
      end

      deduplicate(items)
    end

    def classify_category(text)
      CATEGORIES.each do |category, regex|
        return category if text.to_s.match?(regex)
      end
      "general"
    end

    def parse_deadline(text, ref_date = Date.today)
      s = text.to_s

      # ISO YYYY-MM-DD
      if (m = s.match(/\b(20\d{2}-\d{2}-\d{2})\b/))
        return Date.iso8601(m[1]).iso8601 rescue nil
      end

      # MM/DD/YYYY or MM/DD
      if (m = s.match(/\b(\d{1,2})\/(\d{1,2})(?:\/(20\d{2}))?\b/))
        month = m[1].to_i
        day = m[2].to_i
        year = m[3] ? m[3].to_i : ref_date.year
        return Date.new(year, month, day).iso8601 rescue nil
      end

      # Month DD(, YYYY)
      if (m = s.match(/\b(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\s+(\d{1,2})(?:st|nd|rd|th)?(?:,?\s*(20\d{2}))?\b/i))
        month = MONTHS[m[1].downcase]
        day = m[2].to_i
        year = m[3] ? m[3].to_i : ref_date.year
        if month && day.between?(1, 31)
          d = Date.new(year, month, day) rescue nil
          d = (Date.new(year + 1, month, day) rescue nil) if d && !m[3] && d < (ref_date - 30)
          return d&.iso8601
        end
      end

      # Relative days/hours/weeks
      if (m = s.match(/\b(?:within|in)\s+(\d+)\s+(hour|hours|hr|hrs|day|days|business\s+days?|week|weeks)\b/i))
        n = m[1].to_i
        unit = m[2].downcase
        return case unit
               when /hour|hr/ then (ref_date + [(n / 24.0).ceil, 1].max).iso8601
               when /week/ then (ref_date + (n * 7)).iso8601
               else (ref_date + n).iso8601
               end
      end

      return ref_date.iso8601 if s.match?(/\b(?:today|eod|end\s+of\s+day|tonight)\b/i)
      return (ref_date + 1).iso8601 if s.match?(/\btomorrow\b/i)

      if s.match?(/\b(?:end\s+of\s+(?:the\s+)?week|eow)\b/i)
        days_to_fri = (5 - ref_date.wday) % 7
        return (ref_date + days_to_fri).iso8601
      end

      if s.match?(/\b(?:end\s+of\s+(?:the\s+)?month|eom)\b/i)
        return Date.new(ref_date.year, ref_date.month, -1).iso8601
      end

      if (m = s.match(/\b(next|this)?\s*(monday|mon|tuesday|tue|tues|wednesday|wed|thursday|thu|thurs|friday|fri|saturday|sat|sunday|sun)\b/i))
        target_wday = WEEKDAYS[m[2].downcase]
        if target_wday
          delta = (target_wday - ref_date.wday) % 7
          delta = 7 if delta.zero? || (m[1]&.downcase == "next" && delta <= 3)
          return (ref_date + delta).iso8601
        end
      end

      nil
    end

    def analyze_draft_promise(text:, customer: nil, owner: nil, deadline: nil, reference_date: Date.today)
      ref = parse_ref_date(reference_date)
      parsed_deadline = deadline && !deadline.to_s.strip.empty? ? (parse_deadline(deadline.to_s, ref) || deadline.to_s) : parse_deadline(text, ref)
      parsed_customer = customer && !customer.to_s.strip.empty? ? customer.to_s.strip : (extract_customer_from_sentence(text) || "Customer")
      parsed_owner = owner && !owner.to_s.strip.empty? ? owner.to_s.strip : (extract_named_owner(text, []) || "Unassigned")
      category = classify_category(text)

      {
        promise: clean_promise_text(text),
        customer: parsed_customer,
        owner: parsed_owner,
        deadline: parsed_deadline,
        promised_at: ref.iso8601,
        category: category
      }
    end

    private

    def extract_sentences(text, ref_date:, default_customer:, default_owner:, team_members:)
      results = []
      sentences = text.to_s.split(/(?<=[.!?])\s+|\r?\n+/)

      sentences.each do |sentence|
        s = sentence.strip
        next if s.length < 12

        matched_promise = match_promise_clause(s)
        next unless matched_promise

        deadline = parse_deadline(s, ref_date)
        # Require either strong promise verb + concrete action or a deadline/commitment keyword
        has_action = matched_promise.match?(/\b(deliver|send|ship|fix|patch|provide|share|complete|prepare|deploy|configure|schedule|resolve|build|implement|enable|grant|review|update|audit|submit|sign|publish|integrate|give|offer|get\s+back)\b/i)
        next unless has_action || deadline || s.match?(/\b(commit|promise|action\s+item|deliverable|guarantee)\b/i)

        owner = extract_named_owner(s, team_members) || default_owner
        customer = extract_customer_from_sentence(s) || default_customer
        category = classify_category(s)

        confidence = 0.72
        confidence += 0.10 if deadline
        confidence += 0.08 if has_action
        confidence += 0.05 if s.match?(/\b(commit|promise|deliver|deadline|by\s+)\b/i)
        confidence = [confidence, 0.96].min.round(2)

        results << {
          promise: clean_promise_text(matched_promise),
          customer: customer,
          owner: owner,
          deadline: deadline,
          promised_at: ref_date.iso8601,
          category: category,
          evidence_quote: s,
          confidence: confidence
        }
      end

      results
    end

    def match_promise_clause(sentence)
      return nil if sentence.match?(/\A(?:hi|hello|dear|thanks|thank\s+you|best|regards|cheers)\b/i) && sentence.length < 40
      return nil if sentence.strip.end_with?("?") && !sentence.match?(/\b(?:action\s+item|commit|promise)\b/i)

      PROMISE_PATTERNS.each do |regex|
        if (m = sentence.match(regex))
          if m.captures.length >= 2
            return "#{m[1]} will #{sentence[sentence.index('will') ? sentence.index('will') + 5..-1 : 0]}".strip if sentence.include?("will")
            return m[0].strip
          end
          return m[1].strip
        end
      end

      # Also detect explicit owner assignment like "Owner: Priya - Ship CSV export by Friday"
      if (m = sentence.match(/\b(?:assigned\s+to|owner\s*:)\s*[A-Za-z ]+[\-–:]\s*(.+)/i))
        return m[1].strip
      end

      nil
    end

    def clean_promise_text(raw)
      txt = raw.to_s.strip
      txt = txt.sub(/\A(?:to|that\s+we(?:'ll|\s+will)?)\s+/i, "")
      txt = txt.sub(/[.!;]+\z/, "").strip
      txt = txt[0].upcase + txt[1..-1] unless txt.empty?
      txt
    end

    def extract_named_owner(sentence, team_members)
      # Explicit "Owner: Name" or "@Name"
      if (m = sentence.match(/\bowner\s*:\s*([A-Z][a-z]+(?:\s+[A-Z][a-z]+)?)/))
        return m[1].strip
      end

      if (m = sentence.match(/@([A-Za-z]+(?:\s+[A-Za-z]+)?)/))
        name = m[1].strip
        match = team_members.find { |tm| tm["name"].downcase.start_with?(name.downcase) }
        return match ? match["name"] : name
      end

      team_members.each do |tm|
        first = tm["name"].to_s.split.first
        next if first.nil? || first.length < 2

        if sentence.match?(/\b#{Regexp.escape(tm["name"])}\b/i) || sentence.match?(/\b#{Regexp.escape(first)}\s+(?:will|to|is\s+going\s+to)\b/i)
          return tm["name"]
        end
      end

      if (m = sentence.match(/\b([A-Z][a-z]+(?:\s+[A-Z][a-z]+)?)\s+(?:will|shall|is\s+going\s+to)\b/))
        candidate = m[1].strip
        return candidate unless %w[We They Customer Client Team Someone Nobody Everyone].include?(candidate)
      end

      nil
    end

    def resolve_owner_for_speaker(speaker, team_members)
      return nil if speaker.nil? || speaker.strip.empty?

      cleaned = speaker.strip
      found = team_members.find do |tm|
        tm["name"].casecmp?(cleaned) || tm["name"].downcase.start_with?(cleaned.downcase)
      end
      found ? found["name"] : cleaned
    end

    def extract_customer_from_sentence(sentence)
      if (m = sentence.match(/\b(?:for|to|with)\s+([A-Z][A-Za-z0-9&.\-]+(?:\s+[A-Z][A-Za-z0-9&.\-]+){0,2})\b/))
        candidate = m[1].strip
        stop_words = %w[Friday Monday Tuesday Wednesday Thursday Saturday Sunday Tomorrow Today Next This End EOD Q1 Q2 Q3 Q4 January February March April May June July August September October November December]
        return candidate unless stop_words.include?(candidate.split.first)
      end
      nil
    end

    def infer_customer_from_email(sender:, recipients:, subject:, body:)
      combined = "#{subject} #{body}"
      if (m = combined.match(/\b(?:for|with|from|account|client|customer)\s+([A-Z][A-Za-z0-9&]+(?:\s+(?:Corp|Inc|LLC|Ltd|Labs|Systems|Health|Bank|Group|Tech|AI|Co))?)/))
        return m[1].strip unless %w[Our Your Their This That].include?(m[1])
      end

      # Infer from external recipient or sender domain
      addresses = "#{recipients}, #{sender}".split(/[,;]/).map(&:strip)
      addresses.each do |addr|
        next unless (dm = addr.match(/@([a-z0-9\-]+)\.[a-z]{2,}/i))

        domain = dm[1]
        next if %w[gmail outlook yahoo icloud protonmail].include?(domain.downcase)

        return domain.split(/[-_]/).map(&:capitalize).join(" ")
      end

      "External Customer"
    end

    def infer_customer_from_meeting(title:, participants:, transcript:)
      if (m = title.to_s.match(/(?:with|for|x|\/|-|—)\s*([A-Z][A-Za-z0-9&. ]{2,30})/))
        return m[1].strip
      end

      extract_customer_from_sentence(transcript) ||
        participants.find { |p| p.include?("(") }&.slice(/\(([^)]+)\)/, 1) ||
        "Meeting Customer"
    end

    def infer_person_name(sender, team_members)
      email_match = sender.to_s.match(/([^<\s]+@[^>\s]+)/)
      addr = email_match ? email_match[1].downcase : sender.to_s.downcase
      found = team_members.find { |tm| tm["email"].downcase == addr }
      return found["name"] if found

      if (m = sender.to_s.match(/\A"?([^"<]+)"?\s*</))
        return m[1].strip
      end

      local = addr.split("@").first.to_s
      return local.split(/[._-]/).map(&:capitalize).join(" ") unless local.empty?

      "Account Owner"
    end

    def parse_ref_date(value)
      return value if value.is_a?(Date)
      return Date.today if value.nil? || value.to_s.strip.empty?

      Date.parse(value.to_s)
    rescue ArgumentError
      Date.today
    end

    def deduplicate(items)
      seen = {}
      items.select do |item|
        key = item[:promise].downcase.gsub(/[^a-z0-9]/, "")[0, 50]
        next false if seen[key]

        seen[key] = true
        true
      end
    end

    def extract_via_llm(source_type:, context:, ref_date:, default_customer:, default_owner:)
      system_prompt = <<~PROMPT
        You extract business commitments/promises made to customers from #{source_type}s.
        Return a JSON array of objects, each with keys:
        - "promise": concise description of what was promised
        - "customer": customer/company name (fallback "#{default_customer}")
        - "owner": responsible person (fallback "#{default_owner}")
        - "deadline": ISO date YYYY-MM-DD resolved relative to #{ref_date}, or null if none
        - "category": one of #{CATEGORIES.keys.join(', ')}, general
        - "evidence_quote": verbatim quote from source
        - "confidence": float 0.0-1.0
      PROMPT

      parsed = @llm.complete_json(system_prompt: system_prompt, user_prompt: context)
      return nil unless parsed.is_a?(Array)

      parsed.map do |row|
        next unless row.is_a?(Hash) && row["promise"].to_s.strip.length > 3

        {
          promise: row["promise"].to_s.strip,
          customer: (row["customer"].to_s.strip.empty? ? default_customer : row["customer"].to_s.strip),
          owner: (row["owner"].to_s.strip.empty? ? default_owner : row["owner"].to_s.strip),
          deadline: row["deadline"] ? row["deadline"].to_s.strip : nil,
          promised_at: ref_date.iso8601,
          category: row["category"].to_s.strip.empty? ? classify_category(row["promise"]) : row["category"].to_s.strip,
          evidence_quote: row["evidence_quote"].to_s.strip,
          confidence: (row["confidence"] || 0.9).to_f
        }
      end.compact
    end
  end
end
