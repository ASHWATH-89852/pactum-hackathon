# frozen_string_literal: true

require "open3"
require "json"
require "monitor"
require "fileutils"

module PromiseLedger
  class DB
    attr_reader :path

    class TransactionContext
      def initialize(db, stdin, stdout, stderr)
        @db = db
        @stdin = stdin
        @stdout = stdout
        @stderr = stderr
      end

      def query(sql, params = {})
        bound = @db.send(:bind_params, sql, params)
        send_and_read(bound)
      end

      def query_one(sql, params = {})
        query(sql, params).first
      end

      def execute(sql, params = {})
        bound = @db.send(:bind_params, sql, params)
        send_and_read(bound)
        true
      end

      def insert(sql, params = {})
        bound = @db.send(:bind_params, sql, params)
        rows = send_and_read("#{bound}; SELECT last_insert_rowid() AS id;")
        rows.last ? rows.last["id"].to_i : nil
      end

      private

      def send_and_read(sql)
        @stdin.puts("#{sql};")
        @stdin.puts("SELECT '__PL_TX_END__' AS __marker__;")
        @stdin.flush

        buf = +""
        while (line = @stdout.gets)
          break if line.include?("__PL_TX_END__")

          buf << line
        end

        err_msg = read_nonblock_stderr
        raise "SQLite transaction error: #{err_msg}" unless err_msg.empty?

        cleaned = buf.strip
        return [] if cleaned.empty?

        # In -json mode, a multi-statement query could return multiple JSON arrays if more than one SELECT ran
        # Usually there's at most one JSON array before __PL_TX_END__
        JSON.parse(cleaned)
      end

      def read_nonblock_stderr
        out = +""
        loop do
          chunk = @stderr.read_nonblock(4096)
          out << chunk
        end
      rescue IO::WaitReadable, EOFError
        out.strip
      end
    end

    def initialize(db_path)
      @path = db_path
      FileUtils.mkdir_p(File.dirname(@path))
      @monitor = Monitor.new
      migrate!
    end

    def query(sql, params = {})
      full_sql = bind_params(sql, params)
      out = execute_raw(full_sql, json: true)
      return [] if out.strip.empty?

      JSON.parse(out)
    end

    def query_one(sql, params = {})
      query(sql, params).first
    end

    def execute(sql, params = {})
      full_sql = bind_params(sql, params)
      execute_raw(full_sql, json: false)
      true
    end

    def insert(sql, params = {})
      full_sql = "#{bind_params(sql, params)}; SELECT last_insert_rowid() AS id;"
      out = execute_raw(full_sql, json: true)
      rows = out.strip.empty? ? [] : JSON.parse(out)
      rows.last ? rows.last["id"].to_i : nil
    end

    def transaction
      @monitor.synchronize do
        Open3.popen3("sqlite3", @path, "-json") do |stdin, stdout, stderr, wait_thr|
          stdin.puts(".timeout 5000")
          stdin.puts("PRAGMA foreign_keys = ON;")
          stdin.puts("BEGIN IMMEDIATE;")
          stdin.flush

          tx = TransactionContext.new(self, stdin, stdout, stderr)
          begin
            result = yield(tx)
            tx.execute("COMMIT")
            stdin.close
            wait_thr.value
            result
          rescue StandardError => e
            begin
              stdin.puts("ROLLBACK;")
              stdin.close
            rescue StandardError
              nil
            end
            wait_thr.value rescue nil
            raise e
          end
        end
      end
    end

    private

    def execute_raw(sql, json:)
      @monitor.synchronize do
        run_sqlite(sql, json: json)
      end
    end

    def run_sqlite(sql, json:)
      preamble = ".timeout 5000\nPRAGMA foreign_keys = ON;\n"
      args = ["sqlite3", @path]
      args << "-json" if json
      stdout, stderr, status = Open3.capture3(*args, stdin_data: preamble + sql + "\n")
      unless status.success?
        raise "SQLite error (exit #{status.exitstatus}): #{stderr.strip}\nSQL: #{sql}"
      end

      stdout
    end

    def bind_params(sql, params)
      return sql if params.nil? || params.empty?

      keys = params.keys.sort_by { |k| -k.to_s.length }
      bound = sql.dup
      keys.each do |key|
        val = params[key]
        token = key.to_s.start_with?(":") ? key.to_s : ":#{key}"
        literal = to_sql_literal(val)
        bound = bound.gsub(/(?<![A-Za-z0-9_])#{Regexp.escape(token)}(?![A-Za-z0-9_])/, literal)
      end
      bound
    end

    def to_sql_literal(val)
      case val
      when nil
        "NULL"
      when Integer
        val.to_s
      when Float
        val.finite? ? val.to_s : "NULL"
      when true
        "1"
      when false
        "0"
      else
        str = val.to_s.encode("UTF-8", invalid: :replace, undef: :replace, replace: "?").delete("\0")
        hex = str.b.unpack1("H*")
        "CAST(X'#{hex}' AS TEXT)"
      end
    end

    def migrate!
      execute(<<~SQL)
        PRAGMA journal_mode = WAL;

        CREATE TABLE IF NOT EXISTS companies (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL,
          slug TEXT NOT NULL UNIQUE,
          industry TEXT DEFAULT 'B2B SaaS',
          created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS users (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          company_id INTEGER NOT NULL REFERENCES companies(id) ON DELETE CASCADE,
          email TEXT NOT NULL UNIQUE,
          name TEXT NOT NULL,
          role TEXT NOT NULL DEFAULT 'member',
          password_hash TEXT NOT NULL,
          created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS sessions (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          token TEXT NOT NULL UNIQUE,
          user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
          company_id INTEGER NOT NULL REFERENCES companies(id) ON DELETE CASCADE,
          expires_at TEXT NOT NULL,
          created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS workspace_settings (
          company_id INTEGER PRIMARY KEY REFERENCES companies(id) ON DELETE CASCADE,
          llm_provider TEXT DEFAULT 'builtin',
          llm_api_key TEXT DEFAULT '',
          llm_model TEXT DEFAULT '',
          email_provider TEXT DEFAULT 'sandbox_inbox',
          imap_host TEXT DEFAULT '',
          imap_port INTEGER DEFAULT 993,
          smtp_host TEXT DEFAULT '',
          smtp_port INTEGER DEFAULT 587,
          email_username TEXT DEFAULT '',
          email_password TEXT DEFAULT '',
          authorized_addresses TEXT DEFAULT '[]',
          updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS emails (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          company_id INTEGER NOT NULL REFERENCES companies(id) ON DELETE CASCADE,
          external_id TEXT,
          direction TEXT NOT NULL DEFAULT 'inbound',
          sender TEXT NOT NULL,
          recipients TEXT NOT NULL,
          subject TEXT NOT NULL,
          body TEXT NOT NULL,
          received_at TEXT NOT NULL,
          authorized INTEGER NOT NULL DEFAULT 1,
          processed INTEGER NOT NULL DEFAULT 0,
          created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS meetings (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          company_id INTEGER NOT NULL REFERENCES companies(id) ON DELETE CASCADE,
          title TEXT NOT NULL,
          meeting_date TEXT NOT NULL,
          participants TEXT DEFAULT '[]',
          source_type TEXT NOT NULL DEFAULT 'transcript',
          original_filename TEXT DEFAULT '',
          stored_path TEXT DEFAULT '',
          mime_type TEXT DEFAULT '',
          file_size INTEGER DEFAULT 0,
          transcript TEXT NOT NULL,
          summary TEXT DEFAULT '',
          created_by INTEGER REFERENCES users(id) ON DELETE SET NULL,
          created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS commitments (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          company_id INTEGER NOT NULL REFERENCES companies(id) ON DELETE CASCADE,
          promise TEXT NOT NULL,
          customer TEXT NOT NULL,
          owner TEXT NOT NULL,
          owner_email TEXT DEFAULT '',
          deadline TEXT,
          promised_at TEXT NOT NULL,
          lead_time_days INTEGER,
          category TEXT NOT NULL DEFAULT 'general',
          status TEXT NOT NULL DEFAULT 'pending',
          fulfilled_at TEXT,
          days_delta INTEGER,
          source_type TEXT NOT NULL DEFAULT 'manual',
          source_id INTEGER,
          evidence_quote TEXT DEFAULT '',
          confidence REAL DEFAULT 0.85,
          risk_score INTEGER DEFAULT 0,
          risk_level TEXT DEFAULT 'low',
          risk_reason TEXT DEFAULT '',
          notes TEXT DEFAULT '',
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS hindsight_memories (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          company_id INTEGER NOT NULL REFERENCES companies(id) ON DELETE CASCADE,
          commitment_id INTEGER REFERENCES commitments(id) ON DELETE SET NULL,
          memory_type TEXT NOT NULL DEFAULT 'outcome',
          category TEXT NOT NULL,
          customer TEXT DEFAULT '',
          owner TEXT DEFAULT '',
          outcome TEXT NOT NULL,
          days_delta INTEGER DEFAULT 0,
          lead_time_days INTEGER,
          lesson TEXT NOT NULL,
          created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS email_drafts (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          company_id INTEGER NOT NULL REFERENCES companies(id) ON DELETE CASCADE,
          commitment_id INTEGER REFERENCES commitments(id) ON DELETE CASCADE,
          to_email TEXT NOT NULL,
          to_name TEXT DEFAULT '',
          subject TEXT NOT NULL,
          body TEXT NOT NULL,
          tone TEXT NOT NULL DEFAULT 'professional',
          purpose TEXT NOT NULL DEFAULT 'follow_up',
          status TEXT NOT NULL DEFAULT 'pending_approval',
          approved_by INTEGER REFERENCES users(id) ON DELETE SET NULL,
          approved_at TEXT,
          sent_at TEXT,
          delivery_mode TEXT DEFAULT '',
          delivery_log TEXT DEFAULT '',
          created_by INTEGER REFERENCES users(id) ON DELETE SET NULL,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS ai_conversations (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          company_id INTEGER NOT NULL REFERENCES companies(id) ON DELETE CASCADE,
          user_id INTEGER REFERENCES users(id) ON DELETE SET NULL,
          question TEXT NOT NULL,
          answer TEXT NOT NULL,
          cited_commitment_ids TEXT DEFAULT '[]',
          created_at TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_users_company ON users(company_id);
        CREATE INDEX IF NOT EXISTS idx_sessions_token ON sessions(token);
        CREATE INDEX IF NOT EXISTS idx_commitments_company ON commitments(company_id, status, deadline);
        CREATE INDEX IF NOT EXISTS idx_emails_company ON emails(company_id, received_at);
        CREATE INDEX IF NOT EXISTS idx_meetings_company ON meetings(company_id, meeting_date);
        CREATE INDEX IF NOT EXISTS idx_hindsight_company ON hindsight_memories(company_id, category);
        CREATE INDEX IF NOT EXISTS idx_drafts_company ON email_drafts(company_id, status);
      SQL
    end
  end
end
