# frozen_string_literal: true

require "openssl"
require "securerandom"
require "time"

module PromiseLedger
  class AuthError < StandardError; end

  class AuthService
    ITERATIONS = 100_000
    KEY_LEN = 32
    SESSION_TTL_SECONDS = 7 * 24 * 3600

    def initialize(db)
      @db = db
    end

    def register_company(company_name:, industry: "B2B SaaS", admin_name:, email:, password:)
      company_name = company_name.to_s.strip
      admin_name = admin_name.to_s.strip
      email = normalize_email(email)
      password = password.to_s
      industry = industry.to_s.strip
      industry = "B2B SaaS" if industry.empty?

      raise AuthError, "Company name is required" if company_name.empty?
      raise AuthError, "Admin name is required" if admin_name.empty?
      raise AuthError, "Valid email is required" unless valid_email?(email)
      raise AuthError, "Password must be at least 8 characters" if password.length < 8

      existing = @db.query_one("SELECT id FROM users WHERE email = :email", email: email)
      raise AuthError, "An account with this email already exists" if existing

      now = Time.now.utc.iso8601
      slug = unique_slug(company_name)
      pw_hash = hash_password(password)

      result = @db.transaction do |tx|
        company_id = tx.insert(
          "INSERT INTO companies (name, slug, industry, created_at) VALUES (:name, :slug, :industry, :created_at)",
          name: company_name, slug: slug, industry: industry, created_at: now
        )

        user_id = tx.insert(
          "INSERT INTO users (company_id, email, name, role, password_hash, created_at) VALUES (:company_id, :email, :name, :role, :password_hash, :created_at)",
          company_id: company_id, email: email, name: admin_name, role: "admin", password_hash: pw_hash, created_at: now
        )

        domain = email.split("@", 2).last
        tx.execute(
          "INSERT INTO workspace_settings (company_id, authorized_addresses, updated_at) VALUES (:company_id, :auth_addrs, :updated_at)",
          company_id: company_id, auth_addrs: JSON.generate([email, "*@#{domain}"]), updated_at: now
        )

        token = create_session_in_tx(tx, user_id, company_id, now)
        { company_id: company_id, user_id: user_id, token: token }
      end

      session_payload(result[:token])
    end

    def login(email:, password:)
      email = normalize_email(email)
      password = password.to_s
      raise AuthError, "Email and password are required" if email.empty? || password.empty?

      user = @db.query_one(
        "SELECT id, company_id, email, name, role, password_hash FROM users WHERE email = :email",
        email: email
      )
      raise AuthError, "Invalid email or password" unless user && verify_password(password, user["password_hash"])

      now = Time.now.utc.iso8601
      token = @db.transaction do |tx|
        create_session_in_tx(tx, user["id"], user["company_id"], now)
      end

      session_payload(token)
    end

    def authenticate(token)
      return nil if token.nil? || token.strip.empty?

      now = Time.now.utc.iso8601
      row = @db.query_one(<<~SQL, token: token.strip, now: now)
        SELECT s.token, s.expires_at,
               u.id AS user_id, u.email AS user_email, u.name AS user_name, u.role AS user_role,
               c.id AS company_id, c.name AS company_name, c.slug AS company_slug, c.industry AS company_industry
        FROM sessions s
        JOIN users u ON u.id = s.user_id AND u.company_id = s.company_id
        JOIN companies c ON c.id = s.company_id
        WHERE s.token = :token AND s.expires_at > :now
      SQL
      return nil unless row

      {
        token: row["token"],
        expires_at: row["expires_at"],
        user: {
          id: row["user_id"],
          email: row["user_email"],
          name: row["user_name"],
          role: row["user_role"],
          company_id: row["company_id"]
        },
        company: {
          id: row["company_id"],
          name: row["company_name"],
          slug: row["company_slug"],
          industry: row["company_industry"]
        }
      }
    end

    def logout(token)
      return if token.nil? || token.strip.empty?

      @db.execute("DELETE FROM sessions WHERE token = :token", token: token.strip)
    end

    def add_member(company_id:, requester_role:, name:, email:, password:, role: "member")
      raise AuthError, "Only workspace admins can add team members" unless requester_role == "admin"

      name = name.to_s.strip
      email = normalize_email(email)
      password = password.to_s
      role = %w[admin member].include?(role.to_s) ? role.to_s : "member"

      raise AuthError, "Member name is required" if name.empty?
      raise AuthError, "Valid email is required" unless valid_email?(email)
      raise AuthError, "Password must be at least 8 characters" if password.length < 8

      existing = @db.query_one("SELECT id FROM users WHERE email = :email", email: email)
      raise AuthError, "An account with this email already exists" if existing

      now = Time.now.utc.iso8601
      pw_hash = hash_password(password)
      id = @db.insert(
        "INSERT INTO users (company_id, email, name, role, password_hash, created_at) VALUES (:company_id, :email, :name, :role, :password_hash, :created_at)",
        company_id: company_id, email: email, name: name, role: role, password_hash: pw_hash, created_at: now
      )

      @db.query_one("SELECT id, company_id, email, name, role, created_at FROM users WHERE id = :id", id: id)
    end

    def list_members(company_id:)
      @db.query(
        "SELECT id, company_id, email, name, role, created_at FROM users WHERE company_id = :company_id ORDER BY id ASC",
        company_id: company_id
      )
    end

    private

    def session_payload(token)
      auth = authenticate(token)
      raise AuthError, "Failed to create session" unless auth

      auth
    end

    def create_session_in_tx(tx, user_id, company_id, now)
      token = SecureRandom.hex(32)
      expires_at = (Time.now.utc + SESSION_TTL_SECONDS).iso8601
      tx.execute(
        "INSERT INTO sessions (token, user_id, company_id, expires_at, created_at) VALUES (:token, :user_id, :company_id, :expires_at, :created_at)",
        token: token, user_id: user_id, company_id: company_id, expires_at: expires_at, created_at: now
      )
      token
    end

    def normalize_email(email)
      email.to_s.strip.downcase
    end

    def valid_email?(email)
      email.match?(/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/)
    end

    def unique_slug(name)
      base = name.downcase.gsub(/[^a-z0-9]+/, "-").gsub(/\A-+|-+\z/, "")
      base = "workspace" if base.empty?
      candidate = base
      counter = 1
      while @db.query_one("SELECT id FROM companies WHERE slug = :slug", slug: candidate)
        counter += 1
        candidate = "#{base}-#{counter}"
      end
      candidate
    end

    def hash_password(password)
      salt = SecureRandom.hex(16)
      dk = OpenSSL::PKCS5.pbkdf2_hmac(password, salt, ITERATIONS, KEY_LEN, "SHA256").unpack1("H*")
      "pbkdf2_sha256$#{ITERATIONS}$#{salt}$#{dk}"
    end

    def verify_password(password, stored_hash)
      parts = stored_hash.to_s.split("$")
      return false unless parts.length == 4 && parts[0] == "pbkdf2_sha256"

      iterations = parts[1].to_i
      salt = parts[2]
      expected = parts[3]
      actual = OpenSSL::PKCS5.pbkdf2_hmac(password, salt, iterations, KEY_LEN, "SHA256").unpack1("H*")
      secure_compare(actual, expected)
    end

    def secure_compare(a, b)
      return false unless a.bytesize == b.bytesize

      diff = 0
      a.bytes.zip(b.bytes) { |x, y| diff |= (x ^ y) }
      diff.zero?
    end
  end
end
