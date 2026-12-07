# frozen_string_literal: true

require "json"

# Runs the installed Cursor hook commands the way Cursor does and applies Cursor's documented
# rules to what comes back, to show that no failure of a permission hook lets the tool call
# through. The rules are those of Cursor's hooks reference (cursor.com/docs/agent/hooks, read
# on 2026-12-06):
#
# - exit 0: the JSON on stdout decides (`permission`: allow or deny);
# - exit 2: the call is blocked;
# - any other exit status, a crash, a timeout or no output: the call goes through, unless the
#   hook entry sets `failClosed: true`, which blocks it;
# - output that isn't valid JSON blocks the call of a permission hook such as preToolUse.
#
# This is a contract test against those rules, not a session in the Cursor application.
RSpec.describe "Cursor permission hooks", "fail closed" do
  let(:outcome) { Data.define(:decision, :by, :seconds, :message) }

  def cursor(entry, payload, app, env: {}, timeout: entry.fetch("timeout"))
    input = payload.is_a?(String) ? payload : JSON.generate(payload)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    read, write = IO.pipe
    stdin_read, stdin_write = IO.pipe
    pid = Process.spawn({"BUNDLE_GEMFILE" => DummyAppHelper::GEMFILE}.merge(env), "sh", "-c", entry.fetch("command"),
      chdir: app, in: stdin_read, out: write, err: File::NULL, pgroup: true)
    [write, stdin_read].each(&:close)
    stdin_write.write(input)
    stdin_write.close
    output = Thread.new { read.read }
    waiter = Process.detach(pid)
    timed_out = waiter.join(timeout).nil?
    if timed_out
      Process.kill("KILL", -pid)
      waiter.join
    end
    seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    closed = (entry["failClosed"] == true) ? :deny : :allow
    stdout = output.value
    status = waiter.value.exitstatus

    return outcome.new(closed, :client, seconds, nil) if timed_out
    return outcome.new(:deny, :client, seconds, nil) if status == 2
    return outcome.new(closed, :client, seconds, nil) if status != 0 || stdout.strip.empty?

    answer = JSON.parse(stdout)
    outcome.new((answer.fetch("permission") == "deny") ? :deny : :allow, :hook, seconds, answer["agent_message"])
  rescue JSON::ParserError, KeyError
    outcome.new(:deny, :client, seconds, nil)
  ensure
    [read, stdin_write].each { |io| io.close unless io.closed? }
  end

  def with_cursor_app
    with_dummy_app_copy do |app|
      output, status = run_in(app, "bin/rails g agent_harness:install")
      raise "install failed:\n#{output}" unless status.success?

      output, status = run_in(app, "git add -A && git -c user.email=test@example.com -c user.name=Test commit -q -m install && git checkout -q -b feature")
      raise "commit failed:\n#{output}" unless status.success?

      edit, gate = JSON.parse(File.read(File.join(app, ".cursor/hooks.json"))).dig("hooks", "preToolUse")
      yield app, edit, gate
    end
  end

  def write(path) = {"tool_name" => "Write", "tool_input" => {"path" => path}}

  def shell(command) = {"tool_name" => "Shell", "tool_input" => {"command" => command}}

  it "answers for itself whenever it can run: allow, deny, bad input, broken config, broken git" do
    with_cursor_app do |app, edit, gate|
      expect([edit, gate].map { |entry| entry.values_at("matcher", "failClosed") }).to eq([["^(Write|Delete)$", true], ["^Shell$", true]])

      expect(cursor(edit, write("app/models/post.rb"), app)).to have_attributes(decision: :allow, by: :hook)
      expect(cursor(gate, shell("bin/rails test"), app)).to have_attributes(decision: :allow, by: :hook)

      expect(cursor(edit, write("db/migrate/20991231000000_by_hand.rb"), app)).to have_attributes(decision: :deny, by: :hook)
      expect(cursor(gate, shell("git push -u origin HEAD"), app)).to have_attributes(decision: :deny, by: :hook)

      [edit, gate].each do |entry|
        ["not json", "", "[]", JSON.generate("tool_input" => {"command" => "git push"})].each do |input|
          expect(cursor(entry, input, app)).to have_attributes(decision: :deny, by: :hook), "#{entry["command"]} with #{input.inspect}"
        end
      end

      File.write(File.join(app, "config/agent_harness.yml"), "guards: [\n")
      expect(cursor(edit, write("app/models/post.rb"), app)).to have_attributes(decision: :deny, by: :hook)
      expect(cursor(gate, shell("git push"), app)).to have_attributes(decision: :deny, by: :hook)
      expect(cursor(gate, shell("ls"), app)).to have_attributes(decision: :allow, by: :hook), "a command that publishes nothing needs no configuration"
      run_in(app, "git checkout -q config/agent_harness.yml")

      expect(cursor(gate, shell("git push"), app)).to have_attributes(decision: :deny, by: :hook, message: a_string_including("no verification evidence"))
      File.write(File.join(app, ".git/refs/heads/feature"), "#{"1" * 40}\n")
      expect(cursor(gate, shell("git push"), app)).to have_attributes(decision: :deny, by: :hook,
        message: a_string_including("the gate could not check this change (git diff HEAD --name-only --relative -z failed"))
    end
  end

  it "answers before Cursor's timeout when what it runs hangs" do
    with_cursor_app do |app, _edit, gate|
      fake = File.join(app, "tmp/fake_bin")
      FileUtils.mkdir_p(fake)
      File.write(File.join(fake, "git"), "#!/bin/sh\nsleep 60\n")
      FileUtils.chmod(0o755, File.join(fake, "git"))
      path = File.join(app, ".cursor/hooks.json")
      config = JSON.parse(File.read(path))
      config["hooks"]["preToolUse"].last["timeout"] = 20
      File.write(path, JSON.generate(config))
      slow = config["hooks"]["preToolUse"].last

      outcome = cursor(slow, shell("git push"), app, env: {"PATH" => "#{fake}:#{ENV.fetch("PATH")}"})

      expect(outcome).to have_attributes(decision: :deny, by: :hook, message: a_string_including("blocked because the gate guard did not answer within 16s"))
      expect(outcome.seconds).to be < 20
    end
  end

  it "is blocked by failClosed when it can't answer: can't start, crashes, hangs, prints nothing" do
    with_cursor_app do |app, edit, gate|
      binstub = File.join(app, "bin/agent-check")
      original = File.read(binstub)
      open = ->(entry) { entry.except("failClosed") }
      failures = {
        "is not executable" => -> { FileUtils.chmod(0o644, binstub) },
        "is missing" => -> { FileUtils.rm(binstub) },
        "crashes before it can answer" => -> { File.write(binstub, "#!/usr/bin/env ruby\nraise 'boom'\n") },
        "exits 0 without output" => -> { File.write(binstub, "#!/bin/sh\nexit 0\n") },
        "prints something that isn't JSON" => -> { File.write(binstub, "#!/bin/sh\necho oops\n") },
        "hangs past the client's timeout" => -> { File.write(binstub, "#!/bin/sh\nsleep 60\n") }
      }
      failures.each do |failure, breakage|
        File.write(binstub, original)
        FileUtils.chmod(0o755, binstub)
        breakage.call

        {edit => write("db/migrate/20991231000000_by_hand.rb"), gate => shell("git push")}.each do |entry, payload|
          expect(cursor(entry, payload, app, timeout: 2)).to have_attributes(decision: :deny, by: :client), "#{entry["command"]} #{failure}"
        end
        next if failure == "prints something that isn't JSON"

        expect(cursor(open.call(gate), shell("git push"), app, timeout: 2).decision).to eq(:allow), "without failClosed, a hook that #{failure} lets the push through"
      end

      File.write(binstub, original)
      FileUtils.chmod(0o755, binstub)
      expect(cursor(gate, shell("git push"), app, env: {"BUNDLE_GEMFILE" => File.join(app, "missing/Gemfile")})).to have_attributes(decision: :deny, by: :client)
    end
  end
end
