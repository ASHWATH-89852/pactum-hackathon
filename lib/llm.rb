# frozen_string_literal: true

require "net/http"
require "uri"
require "json"

module PromiseLedger
  class LLMClient
    def initialize(settings = {})
      @provider = (settings["llm_provider"] || ENV["LLM_PROVIDER"] || "builtin").to_s
      @api_key = (settings["llm_api_key"] || ENV["GEMINI_API_KEY"] || ENV["OPENAI_API_KEY"] || "").to_s.strip
      @model = (settings["llm_model"] || "").to_s.strip
    end

    def enabled?
      !@api_key.empty? && %w[gemini openai].include?(@provider)
    end

    def complete_text(system_prompt:, user_prompt:, temperature: 0.2)
      return nil unless enabled?

      case @provider
      when "gemini"
        call_gemini(system_prompt, user_prompt, temperature: temperature)
      when "openai"
        call_openai(system_prompt, user_prompt, temperature: temperature)
      end
    rescue StandardError
      nil
    end

    def complete_json(system_prompt:, user_prompt:)
      text = complete_text(
        system_prompt: "#{system_prompt}\nRespond ONLY with valid JSON, without markdown fences.",
        user_prompt: user_prompt,
        temperature: 0.1
      )
      return nil unless text

      cleaned = text.strip.sub(/\A```(?:json)?\s*/i, "").sub(/\s*```\z/, "")
      JSON.parse(cleaned)
    rescue JSON::ParserError
      nil
    end

    private

    def call_gemini(system_prompt, user_prompt, temperature:)
      model = @model.empty? ? "gemini-2.5-flash" : @model
      uri = URI("https://generativelanguage.googleapis.com/v1beta/models/#{model}:generateContent?key=#{@api_key}")
      body = {
        systemInstruction: { parts: [{ text: system_prompt }] },
        contents: [{ role: "user", parts: [{ text: user_prompt }] }],
        generationConfig: { temperature: temperature }
      }
      res = post_json(uri, body)
      return nil unless res.is_a?(Net::HTTPSuccess)

      data = JSON.parse(res.body)
      data.dig("candidates", 0, "content", "parts", 0, "text")
    end

    def call_openai(system_prompt, user_prompt, temperature:)
      model = @model.empty? ? "gpt-4o-mini" : @model
      uri = URI("https://api.openai.com/v1/chat/completions")
      body = {
        model: model,
        temperature: temperature,
        messages: [
          { role: "system", content: system_prompt },
          { role: "user", content: user_prompt }
        ]
      }
      res = post_json(uri, body, "Authorization" => "Bearer #{@api_key}")
      return nil unless res.is_a?(Net::HTTPSuccess)

      data = JSON.parse(res.body)
      data.dig("choices", 0, "message", "content")
    end

    def post_json(uri, body, extra_headers = {})
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = 8
      http.read_timeout = 25
      req = Net::HTTP::Post.new(uri)
      req["Content-Type"] = "application/json"
      extra_headers.each { |k, v| req[k] = v }
      req.body = JSON.generate(body)
      http.request(req)
    end
  end
end
