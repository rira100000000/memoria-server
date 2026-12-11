require "yaml"

module ClaudeCli
  module Backends
    # agy（Antigravity CLI の非対話実行）。ClaudeCli::Runner が使う。
    #
    # claude -p との対応（agy 1.5.29 で確かめたもの。詳しくは docs/CLAUDE_CLI_BACKEND.md）:
    # - システムプロンプト: agy に渡す引数がない。実行ごとの作業場所（workspace）に、カスタムエージェントの
    #   ファイル（.agents/agents/<名前>.md）を書き、--agent で選ぶ。excludeDefaultComponents で agy の既定の指示・
    #   利用者のルール（~/.gemini/AGENTS.md など）・既定のツールを外し、tools で使わせるツールを並べる
    # - MCP: 作業場所の .agents/mcp_config.json に書く。excludeDefaultComponents では、遅れて読み込むツール（call_mcp_tool で
    #   呼ぶもの）の一覧がモデルに見えないので、キャラクターのツールは名前を挙げて eager にする（mcp_memoria_<名前> で見える）
    # - 出力: --output-format stream-json（init / step_update / result）
    # - 構造化出力: --json-schema（スキーマのファイル）。答えは result.structured_output。finish ツールで返すので tools に足す
    # - プロンプト: 長くなるので --input-format stream-json で標準入力から1行で渡す（{"event":"user","message":{"content":...}}）
    # - 非対話: --dangerously-skip-permissions。止めたい操作は --settings の permissions.deny に書く（それでも効く）
    # - ターン数の上限: 相当するものがない
    # - 作業ディレクトリ: 作業場所（エージェントのファイルを置く一時ディレクトリ）で動かし、キャラクターの作業ディレクトリは
    #   --add-dir で足す（そこにある AGENTS.md は読まれない）。どこで作業するかはシステムプロンプトの末尾で伝える
    # - アカウント: agy はサインインを $HOME/.gemini に置くので、HOME（AGY_CLI_HOME）で選ぶ。AGY_CLI_FALLBACK_HOMES を並べると、
    #   利用枠が切れたとき（まだツールを使っていなければ）次の HOME で動き直す。切れた HOME は、戻る時刻まで後回しにする
    # - 会話の記録: agy は1回ごとに会話を $HOME/.gemini/antigravity-cli に残す。利用者の会話の一覧に混ざらないよう、
    #   終わったら消す（AGY_CLI_KEEP_CONVERSATIONS=1 で残す）
    class Agy
      LABEL = "agy"
      AGENT_NAME = "memoria-character"
      # claude -p の組み込みツールの名前 → agy のツールの名前
      TOOL_NAMES = {
        "WebSearch" => %w[search_web],
        "WebFetch" => %w[read_url_content],
        "Read" => %w[view_file list_dir],
        "LS" => %w[list_dir],
        "Glob" => %w[find_by_name],
        "Grep" => %w[grep_search],
        "Write" => %w[write_to_file],
        "Edit" => %w[replace_file_content multi_replace_file_content],
        "MultiEdit" => %w[multi_replace_file_content],
        "Bash" => %w[run_command command_status send_command_input manage_task],
      }.freeze
      # "default"（全部）のときに使わせるもの。ブラウザ操作・サブエージェント・画像生成などは入れない
      DEFAULT_TOOLS = TOOL_NAMES.values.flatten.uniq.freeze
      # json_schema の答えを返すのに使うツール
      FINISH_TOOL = "finish".freeze
      # 記録しないツール（MCP のツール（mcp_ で始まるもの）は MCP サーバが記録する。finish は答え）
      SILENT_TOOLS = %w[call_mcp_tool list_resources read_resource finish].freeze
      MCP_TOOL_PREFIX = "mcp_".freeze
      BUILTIN_EVENT_NAMES = { "search_web" => "web_search", "read_url_content" => "web_fetch", "run_command" => "shell" }.freeze
      BUILTIN_RESULT_CHARS = 1000
      # システムプロンプトに出てくるツールの名前と、agy での名前の違いを伝える
      TOOL_GUIDE = <<~TEXT.freeze
        # ツールの名前
        この指示に出てくる memoria のツールは、名前の頭に mcp_memoria_ が付いた形で出ている（例: semantic_search は mcp_memoria_semantic_search）。
      TEXT

      # 利用枠が切れたことを示す agy のエラー
      QUOTA_ERROR = /quota|RESOURCE_EXHAUSTED|code 429/i
      # 戻る時刻が読めないときに、切れた HOME を後回しにする長さ
      DEFAULT_EXHAUSTED_FOR = 30 * 60
      # 切れた HOME と、それを後回しにする期限（プロセスの中で共有する）
      @exhausted = {}
      @exhausted_mutex = Mutex.new

      class << self
        def exhausted_until(home)
          @exhausted_mutex.synchronize { @exhausted[home.to_s] }
        end

        def mark_exhausted(home, until_time)
          @exhausted_mutex.synchronize { @exhausted[home.to_s] = until_time }
        end

        def reset_exhausted!
          @exhausted_mutex.synchronize { @exhausted.clear }
        end
      end

      attr_reader :command, :home

      # @param home [String, nil] agy に渡す HOME（サインインと会話の記録の置き場所）。nil なら利用者の HOME
      # @param fallback_homes [Array<String>] 利用枠が切れたときに順に使う HOME
      # @param settings [String, nil] --settings に渡す設定ファイル（permissions.deny など）
      # @param keep_conversations [Boolean] agy が残す会話の記録を消さない
      def initialize(command:, home: nil, fallback_homes: [], settings: nil, keep_conversations: false)
        @command = command
        @homes = [home, *fallback_homes].uniq
        @tried = []
        @home = @homes.find { |h| !exhausted?(h) } || @homes.first
        @settings = settings
        @keep_conversations = keep_conversations
      end

      def label
        LABEL
      end

      def env
        @home ? { "HOME" => @home } : {}
      end

      # 利用枠が切れて動けなかったときに、次の HOME に切り替える。ツールをまだ使っていないときだけ（やり直しても二重にならない）。
      # @return [Boolean] 切り替えた（Runner はもう一度動かす）
      def switch_account(error, stdout)
        return false unless error.message.match?(QUOTA_ERROR)
        return false if parse_stream(stdout).any? { |e| e.dig("step_update", "step_type") == "tool" }

        self.class.mark_exhausted(@home, Time.now + exhausted_for(error.message))
        @tried << @home
        following = @homes.reject { |h| @tried.include?(h) }
        nxt = following.find { |h| !exhausted?(h) } || following.first
        return false unless nxt

        Rails.logger.warn("[ClaudeCli::Agy] #{@home || "HOME"} の利用枠が切れたので #{nxt || "HOME"} で動き直します")
        @home = nxt
        true
      end

      # 実行ごとの作業場所。Runner はここをカレントディレクトリにして動かす
      def workspace(dir)
        File.join(dir, "agy")
      end

      # @param model [String] agy のモデル名（例: "gemini-4-hydrogen-medium"）
      # @param work_dir [String, nil] キャラクターの作業ディレクトリ（--add-dir で足す）
      # @param mcp_tools [Array<String>] MCP サーバが出すツールの名前（最初から見せる）
      def command_line(dir:, system_prompt:, model:, mcp_config:, builtin:, json_schema: nil, work_dir: nil, mcp_tools: [])
        root = workspace(dir)
        agents = File.join(root, ".agents", "agents")
        FileUtils.mkdir_p(agents)
        tools = tool_names(builtin)
        tools << FINISH_TOOL if json_schema
        File.write(File.join(agents, "#{AGENT_NAME}.md"), agent_file(system_prompt, tools, work_dir, mcp_config && mcp_tools.any?))
        File.write(File.join(root, ".agents", "mcp_config.json"), JSON.generate(mcp_servers(mcp_config, mcp_tools))) if mcp_config

        cmd = [
          @command,
          "--agent", AGENT_NAME,
          "--output-format", "stream-json",
          "--input-format", "stream-json",
          "--dangerously-skip-permissions",
          "--disable-slash-commands",
          "--print-timeout", "0"
        ]
        cmd += ["--model", model] if model.present?
        cmd += ["--settings", @settings] if @settings
        cmd += ["--add-dir", work_dir] if work_dir
        if json_schema
          schema_path = File.join(dir, "output_schema.json")
          File.write(schema_path, JSON.generate(json_schema))
          cmd += ["--json-schema", schema_path]
        end
        # プロンプトは標準入力から読ませる（--input-format stream-json。-p の値は空にする）
        cmd << "--print="
      end

      # プロンプトを標準入力に渡す形にする
      def stdin(prompt)
        JSON.generate(event: "user", message: { content: prompt }) + "\n"
      end

      def progress_relay(callback)
        ProgressRelay.new(callback)
      end

      # @return [Hash] text: 最終応答、structured: json_schema の形の答え、builtin_events: 組み込みツールの記録
      def parse(stdout, stderr, status, json_schema: nil)
        events = parse_stream(stdout)
        result = events.reverse.find { |e| e["event"] == "result" }&.dig("result")
        unless result
          detail = agy_error(stderr) || stderr.to_s.strip.presence || stdout.to_s.strip.presence || "出力なし"
          raise Error, "終了コード #{status&.exitstatus}: #{detail.truncate(300)}"
        end
        unless result["status"] == "SUCCESS"
          reason = result["error"].presence || agy_error(stderr) || result["status"] || "不明なエラー"
          raise Error, reason.to_s.truncate(300)
        end

        structured = result["structured_output"]
        { text: result["response"].to_s, structured: structured.is_a?(Hash) ? structured : nil,
          builtin_events: builtin_events(events) }
      end

      # 実行のあと、agy が残した会話の記録を消す（失敗しても会話には響かせない）
      def cleanup(stdout)
        return if @keep_conversations

        # サブエージェントの会話も含め、出力に出てくる会話をすべて消す
        ids = stdout.to_s.scan(/"conversation_id":"([0-9a-f-]{36})"/).flatten.uniq
        return if ids.empty?

        _out, _err, status = Open3.capture3({ **env }, @command, "conversations", "clean", "--yes", *ids)
        Rails.logger.warn("[ClaudeCli::Agy] could not clean the conversations #{ids.join(" ")}") unless status.success?
        ids.each { |id| FileUtils.rm_rf(File.join(@home || Dir.home, ".gemini", "antigravity-cli", "brain", id)) }
      rescue StandardError => e
        Rails.logger.warn("[ClaudeCli::Agy] cleanup failed: #{e.class}: #{e.message}")
      end

      # stream-json のうち、ツールを使う前に書いた文を途中経過として渡す。
      # 文は step_update の text_delta で少しずつ届き、その段（step_index）が DONE になったら1つの文になる
      class ProgressRelay < ClaudeCli::ProgressRelay
        private

        def feed_line(line)
          return unless line.strip.start_with?("{")

          step = JSON.parse(line)["step_update"]
          return unless step.is_a?(Hash)

          @texts ||= {}
          case step["step_type"]
          when "agent_response"
            index = step["step_index"]
            (@texts[index] ||= +"") << step["text_delta"].to_s
            if step["state"] == "DONE"
              text = @texts.delete(index).strip
              @pending << text if text.present?
            end
          when "finish"
            # 決まった形の答えを返す直前の文は途中経過ではない（答えの中身が返答になる）
            @pending = []
          when "tool"
            flush if step["state"] == "ACTIVE" && step["tool_name"] != FINISH_TOOL
          end
        rescue JSON::ParserError
          nil
        end
      end

      private

      def exhausted?(home)
        until_time = self.class.exhausted_until(home)
        until_time && Time.now < until_time
      end

      # "Resets in 44h11m43s" から、戻るまでの秒数を読む
      def exhausted_for(message)
        match = message.match(/Resets in (?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?/)
        return DEFAULT_EXHAUSTED_FOR unless match && match.captures.any?

        h, m, sec = match.captures.map(&:to_i)
        [h * 3600 + m * 60 + sec, 60].max
      end

      def tool_names(builtin)
        return DEFAULT_TOOLS.dup if builtin == ["default"]

        builtin.flat_map { |name| TOOL_NAMES.fetch(name) { DEFAULT_TOOLS.include?(name) ? [name] : [] } }.uniq
      end

      # 本文は H1 の見出しごとに分けて読まれる（どの見出しの文もシステムプロンプトに入る）
      def agent_file(system_prompt, tools, work_dir, mcp)
        front = {
          "name" => AGENT_NAME,
          "description" => "memoria のキャラクター",
          "mainAgent" => true,
          "subagent" => false,
          "excludeDefaultComponents" => true,
          "tools" => tools,
        }
        body = system_prompt.to_s
        body += "\n\n#{TOOL_GUIDE}" if mcp
        if work_dir && tools.include?("run_command")
          body += "\n\n# 作業ディレクトリ\nファイルとコマンドの作業は #{work_dir} で行う（コマンドは cd してから実行する）。\n"
        end
        "#{front.to_yaml}---\n#{body}\n"
      end

      # ツールを eager にする。HOME を変えたときも、MCP サーバ（memoria のツール）は利用者の HOME で動かす
      def mcp_servers(mcp_config, tool_names)
        config = mcp_config.deep_stringify_keys
        servers = config.fetch("mcpServers").transform_values do |server|
          server = server.merge("tools" => tool_names.to_h { |name| [name, { "eager" => true }] }) if tool_names.any?
          server = server.merge("env" => { "HOME" => Dir.home }.merge(server["env"] || {})) if @home
          server
        end
        config.merge("mcpServers" => servers)
      end

      def parse_stream(stdout)
        stdout.to_s.each_line.filter_map do |line|
          JSON.parse(line) if line.strip.start_with?("{")
        rescue JSON::ParserError
          nil
        end
      end

      # 標準エラーの "AGY_ERROR: {...}" の行（利用枠切れなど）
      def agy_error(stderr)
        line = stderr.to_s.lines.reverse.find { |l| l.start_with?("AGY_ERROR:") }
        return nil unless line

        parsed = JSON.parse(line.delete_prefix("AGY_ERROR:").strip)
        parsed["short_error"].presence
      rescue JSON::ParserError
        nil
      end

      # 組み込みツール（Web検索・ページの取得・コマンドなど）を、MCP のツールと同じ形の記録にする
      def builtin_events(events)
        events.filter_map do |e|
          step = e["step_update"]
          next unless step.is_a?(Hash) && step["step_type"] == "tool" && %w[DONE ERROR].include?(step["state"])

          info = step["tool_info"] || {}
          tool = info["name"].presence || step["tool_name"].to_s
          next if tool.empty? || SILENT_TOOLS.include?(tool) || tool.start_with?(MCP_TOOL_PREFIX)

          args = (info["parameters"].is_a?(Hash) ? info["parameters"] : {}).transform_values { |v| v.is_a?(String) ? v : v.to_json }
          answer = info["output"].presence || info.dig("error", "message").to_s
          result = { answer: answer.to_s.truncate(BUILTIN_RESULT_CHARS) }
          result[:log] = ["[#{tool}] #{args.values.join(" ").truncate(300)}"]
          { name: BUILTIN_EVENT_NAMES.fetch(tool, tool), args: args, result: result }
        end
      end
    end
  end
end
