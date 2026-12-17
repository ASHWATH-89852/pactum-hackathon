# frozen_string_literal: true

require "json"
require "time"
require "date"
require "securerandom"
require "fileutils"
require "net/http"
require "uri"

module PromiseLedger
  class MeetingService
    RECORDING_EXTS = %w[.mp3 .wav .m4a .mp4 .webm .ogg .aac .flac].freeze
    TRANSCRIPT_EXTS = %w[.txt .md .vtt .srt .json .csv].freeze

    def initialize(db, uploads_dir:, extractor:, commitment_service:)
      @db = db
      @uploads_dir = uploads_dir
      @extractor = extractor
      @commitments = commitment_service
      FileUtils.mkdir_p(@uploads_dir)
    end

    def list_meetings(company_id:)
      rows = @db.query(
        "SELECT * FROM meetings WHERE company_id = :company_id ORDER BY meeting_date DESC, id DESC LIMIT 100",
        company_id: company_id
      )
      rows.map do |r|
        r.merge("participants" => (JSON.parse(r["participants"] || "[]") rescue []))
      end
    end

    def ingest_meeting(company_id:, user_id:, title:, meeting_date: nil, participants: [], transcript: "", file_info: nil)
      title = title.to_s.strip
      title = file_info[:filename] if title.empty? && file_info
      title = "Customer Meeting (#{Date.today})" if title.empty?

      m_date = normalize_date(meeting_date)
      participant_list = normalize_participants(participants)
      stored_path = ""
      original_filename = ""
      mime_type = ""
      file_size = 0
      source_type = "transcript"
      text_body = transcript.to_s.strip

      if file_info && file_info[:data] && !file_info[:data].empty?
        original_filename = File.basename(file_info[:filename].to_s).gsub(/[^A-Za-z0-9._\-]/, "_")
        original_filename = "upload.txt" if original_filename.empty?
        mime_type = file_info[:content_type].to_s
        file_size = file_info[:data].bytesize

        company_dir = File.join(@uploads_dir, "company_#{company_id}")
        FileUtils.mkdir_p(company_dir)
        safe_name = "#{SecureRandom.hex(8)}_#{original_filename}"
        stored_path = File.join(company_dir, safe_name)
        File.binwrite(stored_path, file_info[:data])

        ext = File.extname(original_filename).downcase
        if RECORDING_EXTS.include?(ext) || mime_type.start_with?("audio/", "video/")
          source_type = "recording"
          if text_body.empty?
            transcribed = transcribe_recording_if_configured(company_id, stored_path, original_filename, mime_type)
            if transcribed && !transcribed.strip.empty?
              text_body = transcribed.strip
            else
              text_body = "[Uploaded recording: #{original_filename} (#{file_size} bytes). Configure an OpenAI Whisper API key in Settings for automatic speech-to-text, or paste transcript/notes alongside the recording.]"
            end
          end
        else
          parsed_text = parse_transcript_file(file_info[:data], ext)
          text_body = parsed_text unless parsed_text.strip.empty?
        end
      end

      raise ArgumentError, "Meeting transcript or recording file is required" if text_body.empty?

      if participant_list.empty?
        participant_list = infer_participants_from_transcript(text_body)
      end

      team_members = @db.query("SELECT id, name, email FROM users WHERE company_id = :company_id", company_id: company_id)
      extracted_items = @extractor.extract_from_transcript(
        title: title,
        transcript: text_body,
        meeting_date: m_date,
        participants: participant_list,
        team_members: team_members
      )

      summary = build_summary(title: title, participants: participant_list, extracted_count: extracted_items.length)
      now = Time.now.utc.iso8601

      meeting_id = @db.insert(<<~SQL, company_id: company_id, title: title, meeting_date: m_date, participants: JSON.generate(participant_list), source_type: source_type, original_filename: original_filename, stored_path: stored_path, mime_type: mime_type, file_size: file_size, transcript: text_body, summary: summary, created_by: user_id, now: now)
        INSERT INTO meetings (
          company_id, title, meeting_date, participants, source_type,
          original_filename, stored_path, mime_type, file_size,
          transcript, summary, created_by, created_at
        ) VALUES (
          :company_id, :title, :meeting_date, :participants, :source_type,
          :original_filename, :stored_path, :mime_type, :file_size,
          :transcript, :summary, :created_by, :now
        )
      SQL

      created_commitments = extracted_items.map do |item|
        res = @commitments.create(
          company_id: company_id,
          attrs: {
            "promise" => item[:promise],
            "customer" => item[:customer],
            "owner" => item[:owner],
            "deadline" => item[:deadline],
            "promised_at" => item[:promised_at],
            "category" => item[:category],
            "source_type" => "meeting",
            "source_id" => meeting_id,
            "evidence_quote" => item[:evidence_quote],
            "confidence" => item[:confidence]
          }
        )
        res[:commitment]
      end

      meeting = @db.query_one("SELECT * FROM meetings WHERE id = :id", id: meeting_id)
      meeting["participants"] = participant_list

      {
        meeting: meeting,
        extracted_commitments: created_commitments
      }
    end

    private

    def parse_transcript_file(raw_data, ext)
      utf8 = raw_data.dup.force_encoding("UTF-8").encode("UTF-8", invalid: :replace, undef: :replace, replace: "")
      return utf8 unless ext == ".json"

      parsed = JSON.parse(utf8)
      if parsed.is_a?(Array)
        parsed.map do |turn|
          if turn.is_a?(Hash)
            spk = turn["speaker"] || turn["author"] || "Speaker"
            txt = turn["text"] || turn["utterance"] || turn["content"] || ""
            "#{spk}: #{txt}"
          else
            turn.to_s
          end
        end.join("\n")
      elsif parsed.is_a?(Hash) && parsed["transcript"]
        parsed["transcript"].to_s
      else
        utf8
      end
    rescue JSON::ParserError
      utf8
    end

    def transcribe_recording_if_configured(company_id, file_path, filename, mime_type)
      settings = @db.query_one("SELECT * FROM workspace_settings WHERE company_id = :cid", cid: company_id)
      api_key = settings&.dig("llm_provider") == "openai" ? settings["llm_api_key"].to_s.strip : ENV["OPENAI_API_KEY"].to_s.strip
      return nil if api_key.empty?

      uri = URI("https://api.openai.com/v1/audio/transcriptions")
      boundary = "----PromiseLedgerBoundary#{SecureRandom.hex(8)}"
      audio_bytes = File.binread(file_path)

      body = +""
      body << "--#{boundary}\r\n"
      body << "Content-Disposition: form-data; name=\"model\"\r\n\r\nwhisper-1\r\n"
      body << "--#{boundary}\r\n"
      body << "Content-Disposition: form-data; name=\"file\"; filename=\"#{filename}\"\r\n"
      body << "Content-Type: #{mime_type.empty? ? 'application/octet-stream' : mime_type}\r\n\r\n"
      body << audio_bytes
      body << "\r\n--#{boundary}--\r\n"

      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true
      http.open_timeout = 10
      http.read_timeout = 60
      req = Net::HTTP::Post.new(uri)
      req["Authorization"] = "Bearer #{api_key}"
      req["Content-Type"] = "multipart/form-data; boundary=#{boundary}"
      req.body = body
      res = http.request(req)
      return nil unless res.is_a?(Net::HTTPSuccess)

      JSON.parse(res.body)["text"]
    rescue StandardError
      nil
    end

    def infer_participants_from_transcript(text)
      speakers = []
      text.to_s.each_line do |line|
        if (m = line.strip.match(/\A(?:\[\d{1,2}:\d{2}(?::\d{2})?\]\s*)?([A-Z][A-Za-z0-9 ._-]{1,30}):\s+/))
          name = m[1].strip
          speakers << name unless %w[Action\ Item Commitment Promise Todo Note Summary].include?(name)
        end
      end
      speakers.uniq.first(12)
    end

    def normalize_participants(raw)
      case raw
      when Array
        raw.map(&:to_s).map(&:strip).reject(&:empty?)
      when String
        raw.split(",").map(&:strip).reject(&:empty?)
      else
        []
      end
    end

    def normalize_date(val)
      return Date.today.iso8601 if val.nil? || val.to_s.strip.empty?

      Date.parse(val.to_s).iso8601
    rescue ArgumentError
      Date.today.iso8601
    end

    def build_summary(title:, participants:, extracted_count:)
      part_str = participants.any? ? "Participants: #{participants.join(', ')}. " : ""
      "#{title}. #{part_str}Extracted #{extracted_count} customer commitment(s)."
    end
  end
end
