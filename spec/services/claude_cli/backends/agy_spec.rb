require "rails_helper"

RSpec.describe ClaudeCli::Backends::Agy do
  let(:character) { create(:character) }
  let(:dir) { Dir.mktmpdir }
  let(:conversation_id) { "00000000-0000-4000-8000-000000000000" }

  after { FileUtils.remove_entry(dir) }

  # agy の出力（stream-json）の行
  def init_line
    JSON.generate(event: "init", conversation_id: conversation_id, init: { cwd: "/x", tools: [] })
  end

  def step(index, type, state, **extra)
    JSON.generate(event: "step_update", step_update: { conversation_id: conversation_id, step_index: index, state: state, step_type: type, **extra })
  end

  def result_line(status: "SUCCESS", response: "こんにちは", **extra)
    JSON.generate(event: "result", result: { conversation_id: conversation_id, status: status, response: response, num_turns: 1, **extra })
  end

  # agy の代わりに動くスクリプト。引数・標準入力・カレントディレクトリ・エージェントの定義・MCP の設定・スキーマを記録して、
  # 決めた行を出す。"conversations clean" で呼ばれたら、その引数を別に記録する
  def fake_agy(lines, stderr: "", exit_code: 0)
    path = File.join(dir, "fake_agy")
    File.write(path, <<~RUBY)
      #!/usr/bin/env ruby
      # encoding: utf-8
      require "json"
      $stdin.set_encoding("UTF-8")
      $stdout.set_encoding("UTF-8")
      if ARGV[0] == "conversations"
        File.write(#{File.join(dir, "clean.json").inspect}, JSON.generate(args: ARGV, home: ENV["HOME"]))
        exit 0
      end
      read = ->(p) { File.exist?(p) ? File.read(p) : nil }
      schema = ARGV.include?("--json-schema") ? read.call(ARGV[ARGV.index("--json-schema") + 1]) : nil
      File.write(#{File.join(dir, "args.json").inspect}, JSON.generate(args: ARGV, stdin: $stdin.read, cwd: Dir.pwd,
        agent: read.call(".agents/agents/memoria-character.md"), mcp: read.call(".agents/mcp_config.json"), schema: schema,
        home: ENV["HOME"]))
      puts #{lines.join("\n").inspect}
      $stderr.print #{stderr.inspect}
      exit #{exit_code}
    RUBY
    File.chmod(0o755, path)
    path
  end

  def runner(lines, stderr: "", exit_code: 0, **opts)
    ClaudeCli::Runner.new(backend: "agy", command: fake_agy(lines, stderr: stderr, exit_code: exit_code), **opts)
  end

  def recorded
    JSON.parse(File.read(File.join(dir, "args.json")))
  end

  def option(flag)
    args = recorded["args"]
    args[args.index(flag) + 1]
  end

  def agent_front
    YAML.safe_load(recorded["agent"].split("---\n")[1])
  end

  let(:ok) { [init_line, step(0, "user_input", "DONE"), step(1, "agent_response", "DONE", text_delta: "こんにちは"), result_line] }

  describe "the command line" do
    it "runs a custom agent with stream-json in and out, and the prompt on stdin" do
      runner(ok).run(system_prompt: "SYS", prompt: "こんにちは", model: "gemini-4-hydrogen-low")

      args = recorded["args"]
      expect(option("--agent")).to eq("memoria-character")
      expect(option("--output-format")).to eq("stream-json")
      expect(option("--input-format")).to eq("stream-json")
      expect(option("--model")).to eq("gemini-4-hydrogen-low")
      expect(args).to include("--dangerously-skip-permissions", "--disable-slash-commands")
      expect(args.last).to eq("--print=")
      expect(JSON.parse(recorded["stdin"])).to eq("event" => "user", "message" => { "content" => "こんにちは" })
    end

    it "writes the system prompt as the agent file, without agy's defaults and tools" do
      runner(ok).run(system_prompt: "あなたはテスト用のキャラクター。\n# 見出し\n本文", prompt: "P", model: "m")

      expect(agent_front).to include("name" => "memoria-character", "excludeDefaultComponents" => true, "mainAgent" => true,
                                     "subagent" => false, "tools" => [])
      expect(recorded["agent"]).to include("あなたはテスト用のキャラクター。\n# 見出し\n本文")
      expect(recorded["cwd"]).to end_with("/agy")
      expect(recorded["mcp"]).to be_nil
    end

    it "gives the character's tools over MCP in the workspace and maps the builtin tools" do
      runner(ok).run(system_prompt: "S", prompt: "P", model: "m", character: character, scene: :chat)

      mcp = JSON.parse(recorded["mcp"])
      expect(mcp.dig("mcpServers", "memoria", "args")).to include("--character", character.id.to_s, "--scene", "chat")
      # 名前を挙げたツールだけが最初から見える
      expect(mcp.dig("mcpServers", "memoria", "tools", "long_think")).to eq("eager" => true)
      expect(recorded["agent"]).to include("mcp_memoria_semantic_search")
      expect(agent_front["tools"]).to eq(%w[search_web read_url_content])
    end

    it "lets the character use the file, shell and web tools with default, and works in the work directory" do
      work = File.join(dir, "vault")
      Dir.mkdir(work)
      runner(ok, builtin_tools: "default", work_dir: work).run(system_prompt: "S", prompt: "P", model: "m", character: character, scene: :chat)

      expect(agent_front["tools"]).to include("view_file", "write_to_file", "run_command", "search_web")
      expect(agent_front["tools"]).not_to include("browser_subagent", "invoke_subagent")
      expect(option("--add-dir")).to eq(work)
      expect(recorded["cwd"]).not_to eq(work)
      expect(recorded["agent"]).to include("# 作業ディレクトリ", work)
    end

    it "adds the finish tool and the schema file for a structured answer" do
      schema = { type: "object", properties: { reply: { type: "string" } }, required: ["reply"] }
      runner(ok).run(system_prompt: "S", prompt: "P", model: "m", json_schema: schema)

      expect(agent_front["tools"]).to eq(["finish"])
      expect(JSON.parse(recorded["schema"])).to eq(schema.deep_stringify_keys)
    end

    it "uses the settings file and another HOME, keeping the user's HOME for the MCP server" do
      settings = File.join(dir, "agy-settings.json")
      File.write(settings, "{}")
      home = File.join(dir, "agy-home")
      runner(ok, agy_settings: settings, agy_home: home).run(system_prompt: "S", prompt: "P", model: "m", character: character, scene: :chat)

      expect(option("--settings")).to eq(settings)
      expect(recorded["home"]).to eq(home)
      expect(JSON.parse(recorded["mcp"]).dig("mcpServers", "memoria", "env", "HOME")).to eq(Dir.home)
    end
  end

  describe "reading the output" do
    it "returns the response and the structured answer" do
      lines = [init_line, step(1, "agent_response", "DONE", text_delta: "{\"reply\":\"やあ\"}"), step(2, "finish", "DONE"),
               result_line(response: "{\"reply\":\"やあ\"}", structured_output: { reply: "やあ" })]
      run = runner(lines).run(system_prompt: "S", prompt: "P", model: "gemini-4-neon-high", json_schema: { type: "object" })

      expect(run.text).to eq("{\"reply\":\"やあ\"}")
      expect(run.structured).to eq("reply" => "やあ")
      expect(run.model).to eq("gemini-4-neon-high")
    end

    it "records the builtin tools but not the MCP tools" do
      lines = [
        init_line,
        step(2, "tool", "ACTIVE", tool_name: "search_web", tool_info: { name: "search_web", parameters: { query: "天気" } }),
        step(2, "tool", "DONE", tool_name: "search_web", tool_info: { name: "search_web", parameters: { query: "天気" }, output: "晴れ" }),
        step(3, "tool", "DONE", tool_name: "call_mcp_tool", tool_info: { name: "call_mcp_tool", parameters: { ServerName: "memoria" }, output: "x" }),
        step(3, "tool", "DONE", tool_name: "mcp_memoria_semantic_search", tool_info: { name: "mcp_memoria_semantic_search", parameters: { query: "x" }, output: "x" }),
        step(4, "tool", "ERROR", tool_name: "run_command",
             tool_info: { name: "run_command", parameters: { CommandLine: "git push --force" }, error: { message: "Permission denied" } }),
        result_line
      ]
      events = runner(lines).run(system_prompt: "S", prompt: "P", model: "m").tool_events

      expect(events.map { |e| e[:name] }).to eq(%w[web_search shell])
      expect(events[0][:args]).to eq("query" => "天気")
      expect(events[0][:result][:answer]).to eq("晴れ")
      expect(events[1][:result][:answer]).to eq("Permission denied")
      expect(events[1][:result][:log]).to eq(["[run_command] git push --force"])
    end

    it "raises with agy's error when the run fails" do
      lines = [init_line, result_line(status: "ERROR", response: "", error: "Individual quota reached.")]

      expect { runner(lines, exit_code: 3).run(system_prompt: "S", prompt: "P", model: "m") }
        .to raise_error(ClaudeCli::Error, "Individual quota reached.")
    end

    it "raises with the AGY_ERROR line when there is no result" do
      stderr = "error: x\nAGY_ERROR: {\"short_error\":\"RESOURCE_EXHAUSTED (code 429): quota\"}\n"

      expect { runner([], stderr: stderr, exit_code: 3).run(system_prompt: "S", prompt: "P", model: "m") }
        .to raise_error(ClaudeCli::Error, "終了コード 3: RESOURCE_EXHAUSTED (code 429): quota")
    end
  end

  describe "falling back to another account" do
    before { described_class.reset_exhausted! }
    after { described_class.reset_exhausted! }

    let(:quota) { [init_line, result_line(status: "ERROR", response: "", error: "Individual quota reached. Resets in 2h30m0s.")] }

    # HOME が sub のときだけ答え、ほかでは利用枠切れを返す agy
    def fake_agy_by_home(ok_home)
      path = File.join(dir, "fake_agy_by_home")
      File.write(path, <<~RUBY)
        #!/usr/bin/env ruby
        exit 0 if ARGV[0] == "conversations"
        $stdin.read
        File.open(#{File.join(dir, "homes.log").inspect}, "a") { |f| f.puts ENV["HOME"] }
        puts(ENV["HOME"] == #{ok_home.inspect} ? #{ok.join("\n").inspect} : #{quota.join("\n").inspect})
      RUBY
      File.chmod(0o755, path)
      path
    end

    def homes_tried
      File.readlines(File.join(dir, "homes.log"), chomp: true)
    end

    it "runs again with the next HOME when the quota is used up, and skips the used-up one next time" do
      main = File.join(dir, "main")
      sub = File.join(dir, "sub")
      command = fake_agy_by_home(sub)
      run = ClaudeCli::Runner.new(backend: "agy", command: command, agy_home: main, agy_fallback_homes: [sub])
                             .run(system_prompt: "S", prompt: "P", model: "m")

      expect(run.text).to eq("こんにちは")
      expect(homes_tried).to eq([main, sub])
      expect(described_class.exhausted_until(main)).to be_within(60).of(Time.now + 2.5 * 3600)

      ClaudeCli::Runner.new(backend: "agy", command: command, agy_home: main, agy_fallback_homes: [sub])
                       .run(system_prompt: "S", prompt: "P", model: "m")
      expect(homes_tried).to eq([main, sub, sub])
    end

    it "gives up when every HOME is used up" do
      command = fake_agy_by_home("nowhere")
      runner = ClaudeCli::Runner.new(backend: "agy", command: command, agy_home: File.join(dir, "a"), agy_fallback_homes: [File.join(dir, "b")])

      expect { runner.run(system_prompt: "S", prompt: "P", model: "m") }.to raise_error(ClaudeCli::Error, /quota/)
      expect(homes_tried.size).to eq(2)
    end

    it "does not run again after a tool was used" do
      lines = [init_line, step(2, "tool", "DONE", tool_name: "search_web", tool_info: { name: "search_web" }),
               result_line(status: "ERROR", response: "", error: "Individual quota reached.")]
      runner = runner(lines, agy_home: File.join(dir, "a"), agy_fallback_homes: [File.join(dir, "b")])

      expect { runner.run(system_prompt: "S", prompt: "P", model: "m") }.to raise_error(ClaudeCli::Error, /quota/)
      # 切り替えていない（a を枠切れとしても扱わない）
      expect(described_class.exhausted_until(File.join(dir, "a"))).to be_nil
    end

    it "does not run again for other errors" do
      lines = [init_line, result_line(status: "ERROR", response: "", error: "something else")]
      runner = runner(lines, agy_home: File.join(dir, "a"), agy_fallback_homes: [File.join(dir, "b")])

      expect { runner.run(system_prompt: "S", prompt: "P", model: "m") }.to raise_error(ClaudeCli::Error, "something else")
    end
  end

  describe "the progress" do
    it "passes the text written before a tool, but not the structured answer" do
      lines = [
        init_line,
        step(1, "agent_response", "ACTIVE", text_delta: "調べて"),
        step(1, "agent_response", "DONE", text_delta: "みるね"),
        step(2, "tool", "ACTIVE", tool_name: "call_mcp_tool"),
        step(2, "tool", "DONE", tool_name: "call_mcp_tool"),
        step(3, "agent_response", "DONE", text_delta: "{\"reply\":\"晴れ\"}"),
        step(4, "finish", "DONE"),
        result_line(structured_output: { reply: "晴れ" })
      ]
      progress = []
      runner(lines).run(system_prompt: "S", prompt: "P", model: "m", json_schema: { type: "object" }, on_progress: ->(t) { progress << t })

      expect(progress).to eq(["調べてみるね"])
    end
  end

  describe "cleaning up" do
    it "deletes the conversations agy saved, including those of subagents" do
      child = "11111111-1111-4111-8111-111111111111"
      lines = [init_line, step(2, "tool", "DONE", tool_name: "invoke_subagent", subagent_info: { subagents: [{ conversation_id: child }] }), result_line]
      runner(lines).run(system_prompt: "S", prompt: "P", model: "m")

      clean = JSON.parse(File.read(File.join(dir, "clean.json")))
      expect(clean["args"]).to eq(["conversations", "clean", "--yes", conversation_id, child])
    end

    it "keeps it when asked" do
      runner(ok, agy_keep_conversations: true).run(system_prompt: "S", prompt: "P", model: "m")

      expect(File.exist?(File.join(dir, "clean.json"))).to be(false)
    end
  end
end
