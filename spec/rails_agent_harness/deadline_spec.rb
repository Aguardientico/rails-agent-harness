# frozen_string_literal: true

require "rails_agent_harness/deadline"
require "socket"
require "timeout"

RSpec.describe RailsAgentHarness::Deadline do
  around do |example|
    Dir.mktmpdir("deadline") do |root|
      @root = root
      example.run
    end
  end

  after { RailsAgentHarness::Processes.isolate = false }

  def seconds(client, signature) = described_class.for(root: @root, client: client, signature: signature).seconds

  it "answers before the client's timeout, with a margin between 2 and 15 seconds" do
    expect([10, 30, 60, 300, 4, 3, 1].map { |timeout| described_class.budget(timeout) }).to eq([8, 24.0, 48.0, 285, 2, 1.5, 0.5]),
      "under 4 seconds the hook keeps half of the timeout"
  end

  it "reads each client's timeout in that client's unit" do
    expect(seconds("claude", "bin/agent-check hook pre-tool-use")).to eq(8)
    expect(seconds("claude", "bin/agent-check hook stop")).to eq(285)
    expect(seconds("codex", "client-hook codex gate")).to eq(24)
    expect(seconds("copilot", "client-hook copilot pre")).to eq(48)
    expect(seconds("cursor", "client-hook cursor stop")).to eq(285)
    expect(seconds("gemini", "client-hook gemini gate")).to eq(24)
    expect(seconds("gemini", "client-hook gemini stop")).to eq(285)
    expect { seconds("codex", "client-hook codex nope") }.to raise_error(RailsAgentHarness::Error, /no timeout known/)
  end

  it "follows the timeout the app set for the hook, in every client's layout" do
    {
      ".claude/settings.json" => ["claude", "bin/agent-check hook stop", {"Stop" => [{"hooks" => [{"type" => "command", "command" => "x/bin/agent-check hook stop ; fi", "timeout" => 100}]}]}, 85],
      ".codex/hooks.json" => ["codex", "client-hook codex gate", {"PreToolUse" => [{"matcher" => "^Bash$", "hooks" => [{"command" => '"x/bin/agent-check" client-hook codex gate', "timeout" => 10}]}]}, 8],
      ".github/hooks/rails-agent-harness.json" => ["copilot", "client-hook copilot gate", {"preToolUse" => [{"bash" => "./bin/agent-check client-hook copilot gate", "timeoutSec" => 20}]}, 16],
      ".cursor/hooks.json" => ["cursor", "client-hook cursor gate", {"preToolUse" => [{"command" => "./bin/agent-check client-hook cursor gate", "timeout" => 50}, {"command" => "./bin/agent-check \t client-hook 'cursor' \"gate\"", "timeout" => 5}]}, 3],
      ".gemini/settings.json" => ["gemini", "client-hook gemini gate", {"BeforeTool" => [{"hooks" => [{"command" => '"x/bin/agent-check" client-hook gemini gate', "timeout" => 10_000}]}]}, 8]
    }.each do |path, (client, signature, hooks, expected)|
      touch(@root, path, JSON.generate("hooks" => hooks))

      expect(seconds(client, signature)).to eq(expected), path
    end
  end

  it "reads the timeout from any of Copilot's hook files" do
    touch(@root, ".github/hooks/rails-agent-harness.json", JSON.generate("hooks" => {"preToolUse" => [{"bash" => "./bin/agent-check client-hook copilot gate", "timeoutSec" => 30}]}))
    touch(@root, ".github/hooks/team.json", JSON.generate("hooks" => {"preToolUse" => [{"bash" => "./bin/agent-check client-hook copilot gate", "timeoutSec" => 5}]}))
    touch(@root, ".github/hooks/broken.json", "{")

    expect(seconds("copilot", "client-hook copilot gate")).to eq(3)
  end

  it "falls back to the installer's timeout when the app's configuration doesn't give one" do
    ["not json", "[]", JSON.generate("hooks" => []), JSON.generate("hooks" => {"preToolUse" => [{"command" => "./bin/agent-check client-hook cursor gate", "timeout" => "soon"}]}),
      JSON.generate("hooks" => {"preToolUse" => "x", "stop" => [nil, {"command" => 3}]})].each do |content|
      touch(@root, ".cursor/hooks.json", content)

      expect(seconds("cursor", "client-hook cursor gate")).to eq(24), content
    end
  end

  it "returns the block's value, and raises what the block raises" do
    expect(described_class.new(5).run { :done }).to eq(:done)
    expect { described_class.new(5).run { raise ArgumentError, "bad" } }.to raise_error(ArgumentError, "bad")
  end

  it "expires, stops the subprocesses the block started and abandons the block" do
    finished = false
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    deadline = described_class.new(0.3, grace: 0.1)
    result = deadline.run do
      RailsAgentHarness::Processes.capture("ruby", "-e", 'trap("TERM") {}; sleep 60', chdir: @root)
      finished = true
    end

    expect(result).to equal(described_class::EXPIRED)
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 0.3 + 0.25, "expiry answers first; the subprocess is stopped afterwards"
    expect(finished).to be(false)
    expect { RailsAgentHarness::Processes.capture("ruby", "-e", "1", chdir: @root) }.to raise_error(RailsAgentHarness::Error, /ran out of time/)
  ensure
    deadline&.stop
  end

  it "stops the abandoned subprocesses on #stop, within a grace that fits the client's margin" do
    Dir.mktmpdir("deadline-ready", "/tmp") do |dir|
      path = File.join(dir, "ready.sock")
      script = %(require "socket"; trap("TERM") {}; UNIXSocket.open(#{path.dump}) { |socket| socket.puts(Process.pid) }; sleep 60)
      deadline = described_class.new(8, grace: 0.1)

      UNIXServer.open(path) do |server|
        runner = Thread.new do
          deadline.run { RailsAgentHarness::Processes.capture("ruby", "-e", script, chdir: dir) }
        end
        pid = Timeout.timeout(15) do
          socket = server.accept
          Integer(socket.gets)
        ensure
          socket&.close
        end
        expect(runner.value).to equal(described_class::EXPIRED)
        expect(Process.kill(0, pid)).to eq(1)

        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        deadline.stop
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1
        gone = 50.times.any? do
          Process.kill(0, pid)
          sleep 0.05
          false
        rescue Errno::ESRCH
          true
        end
        expect(gone).to be(true)
      end
    ensure
      deadline&.stop
    end
    expect(described_class.for(root: @root, client: "cursor", signature: "client-hook cursor gate").instance_variable_get(:@grace)).to eq(0.5)
    touch(@root, ".cursor/hooks.json", JSON.generate("hooks" => {"preToolUse" => [{"command" => "./bin/agent-check client-hook cursor gate", "timeout" => 1}]}))
    expect(described_class.for(root: @root, client: "cursor", signature: "client-hook cursor gate").instance_variable_get(:@grace)).to eq(0.125)
  end

  it "stops the subprocesses at once when the hook is interrupted while it waits" do
    Dir.mktmpdir do |dir|
      script = %(File.write(#{File.join(dir, "pid").dump}, Process.pid.to_s); sleep 60)
      main = Thread.current
      interrupter = Thread.new do
        sleep 0.05 until File.exist?(File.join(dir, "pid")) && !File.empty?(File.join(dir, "pid"))
        main.raise(Interrupt)
      end

      expect { described_class.new(30).run { RailsAgentHarness::Processes.capture("ruby", "-e", script, chdir: dir) } }.to raise_error(Interrupt)
      interrupter.join
      pid = File.read(File.join(dir, "pid")).to_i
      gone = 50.times.any? do
        Process.kill(0, pid)
        sleep 0.05
        false
      rescue Errno::ESRCH
        true
      end
      expect(gone).to be(true)
    end
  end

  it "counts the time since the process started" do
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    ran = false

    expect(described_class.new(5, started: now - 60).run { ran = sleep(0.2) }).to equal(described_class::EXPIRED)
    expect(described_class.new(5, started: now - 1).run { :in_time }).to eq(:in_time)
    expect(ran).to be(false)
  end
end
