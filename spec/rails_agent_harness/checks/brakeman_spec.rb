# frozen_string_literal: true

require "json"
require "rails_agent_harness/checks"
require "rails_agent_harness/changed_files"

RSpec.describe RailsAgentHarness::Checks::Brakeman do
  around do |example|
    Dir.mktmpdir("agent_harness_brakeman") do |dir|
      @root = dir
      example.run
    end
  end

  attr_reader :root

  let(:runner) { AgentCheckHelper::FakeRunner.new(output: report) }
  let(:config) { load_config(root) }

  def check(files = %w[app/models/post.rb], runner: self.runner, profile: build_profile, config: self.config)
    described_class.new(root: root, config: config, profile: profile, files: files, runner: runner).call
  end

  def report(warnings: [], errors: []) = JSON.generate("scan_info" => {}, "warnings" => warnings, "errors" => errors)

  def warning(confidence, file: "app/controllers/posts_controller.rb", line: 12)
    {"warning_type" => "SQL Injection", "message" => "Possible SQL injection", "file" => file, "line" => line, "confidence" => confidence}
  end

  it "runs Brakeman quietly with JSON output and its own exit statuses, and passes without warnings" do
    expect(check.status).to eq(:pass)
    expect(runner.calls).to eq([%w[bundle exec brakeman --quiet --no-pager --format json]])
  end

  it "fails on every warning, whatever its confidence" do
    output = report(warnings: [warning("Weak", line: 3), warning("Medium", line: 20), warning("High")])
    result = check(runner: AgentCheckHelper::FakeRunner.new(output: output, exit_status: 3))

    expect(result).to have_attributes(status: :fail, summary: "3 warnings")
    expect(result.details).to eq([
      "app/controllers/posts_controller.rb:12 [High] SQL Injection: Possible SQL injection",
      "app/controllers/posts_controller.rb:20 [Medium] SQL Injection: Possible SQL injection",
      "app/controllers/posts_controller.rb:3 [Weak] SQL Injection: Possible SQL injection"
    ])
  end

  it "fails with only Weak warnings, or warnings with a confidence it doesn't know" do
    [warning("Weak"), warning("Low"), warning(nil)].each do |finding|
      result = check(runner: AgentCheckHelper::FakeRunner.new(output: report(warnings: [finding]), exit_status: 3))

      expect(result).to have_attributes(status: :fail, summary: "1 warning")
    end
  end

  it "parses only stdout, so braces in stderr warnings don't break it" do
    runner = AgentCheckHelper::FakeRunner.new(output: report, stderr: "warning: {a: 1} is deprecated }\n")

    expect(check(runner: runner).status).to eq(:pass)
    expect(runner.options).to eq([{separate_stderr: true}])
  end

  # Brakeman's real error shape: the file is in the message, `location` is its own backtrace.
  def parse_error(file)
    {"error" => "#{file}:3 :: parse error on value \"end\" (kEND) While processing #{file}",
     "location" => "/gems/ruby_parser-3.22.0/lib/ruby_parser.rb:41:in `process'"}
  end

  it "lists files Brakeman couldn't parse next to the warnings" do
    output = report(warnings: [warning("High")], errors: [parse_error("app/models/x.rb")])
    result = check(runner: AgentCheckHelper::FakeRunner.new(output: output, exit_status: 3))

    expect(result).to have_attributes(status: :fail, summary: "1 warning, 1 scan error")
    expect(result.details).to eq([
      "app/controllers/posts_controller.rb:12 [High] SQL Injection: Possible SQL injection",
      "brakeman error: app/models/x.rb:3 :: parse error on value \"end\" (kEND) While processing app/models/x.rb"
    ])
  end

  it "fails on a scan error in any file, changed or not" do
    %w[app/models/post.rb app/models/legacy.rb].each do |file|
      output = report(errors: [parse_error(file)])
      result = check(%w[app/models/post.rb], runner: AgentCheckHelper::FakeRunner.new(output: output, exit_status: 7))

      expect(result).to have_attributes(status: :fail, summary: "1 scan error")
      expect(result.details).to eq(["brakeman error: #{file}:3 :: parse error on value \"end\" (kEND) While processing #{file}"])
    end
  end

  it "fails on a scan error that names no file or isn't an object" do
    output = report(errors: [{"error" => "undefined method `foo' for nil"}, "check crashed"])
    result = check(runner: AgentCheckHelper::FakeRunner.new(output: output, exit_status: 7))

    expect(result).to have_attributes(status: :fail, summary: "2 scan errors")
    expect(result.details).to eq(["brakeman error: undefined method `foo' for nil", "brakeman error: check crashed"])
  end

  it "fails when Brakeman exits non-zero with a clean report" do
    result = check(runner: AgentCheckHelper::FakeRunner.new(output: report, exit_status: 1))

    expect(result).to have_attributes(status: :fail, summary: "brakeman exited with status 1")
  end

  it "also reports an exit status that isn't Brakeman's for the findings it printed" do
    result = check(runner: AgentCheckHelper::FakeRunner.new(output: report(warnings: [warning("High")]), exit_status: 1))

    expect(result).to have_attributes(status: :fail, summary: "1 warning, exit status 1")
    expect(result.details).to eq(["app/controllers/posts_controller.rb:12 [High] SQL Injection: Possible SQL injection"])

    runner = AgentCheckHelper::FakeRunner.new(output: report(warnings: [warning("High")]), stderr: "brakeman: killed\n", exit_status: 137)
    expect(check(runner: runner).details.first).to eq("brakeman: killed")
  end

  it "fails when the JSON isn't a Brakeman report" do
    ["{}", "[]", JSON.generate("warnings" => []), JSON.generate("warnings" => [], "errors" => []), JSON.generate("warnings" => nil, "errors" => []), JSON.generate("warnings" => ["x"], "errors" => []),
      JSON.generate("warnings" => [], "errors" => "boom")].each do |output|
      result = check(runner: AgentCheckHelper::FakeRunner.new(output: output))

      expect(result).to have_attributes(status: :fail, summary: "could not read Brakeman's JSON output (exit status 0)")
    end
  end

  it "fails when the output isn't JSON" do
    result = check(runner: AgentCheckHelper::FakeRunner.new(output: "brakeman: command not found\n", exit_status: 127))

    expect(result).to have_attributes(status: :fail, summary: "could not read Brakeman's JSON output (exit status 127)")
    expect(result.details).to eq(["brakeman: command not found"])
  end

  it "prefers an executable bin/brakeman and honors a configured command" do
    touch(root, "bin/brakeman", executable: true)
    check
    expect(runner.calls.last.first).to eq("bin/brakeman")

    check(config: load_config(root, "checks:\n  brakeman:\n    command: bundle exec brakeman -c config/brakeman.yml\n"))
    expect(runner.calls.last.first(5)).to eq(%w[bundle exec brakeman -c config/brakeman.yml])
  end

  describe "skipping" do
    it "skips when disabled" do
      result = check(config: load_config(root, "checks:\n  brakeman:\n    enabled: false\n"))

      expect(result.status).to eq(:skip)
      expect(runner.calls).to be_empty
    end

    it "skips when Brakeman isn't detected and no command is configured" do
      expect(check(profile: build_profile(brakeman: false)).summary).to eq("Brakeman not detected")
    end

    it "skips when nothing Brakeman reads changed" do
      expect(check(%w[spec/models/post_spec.rb README.md]).summary).to eq("no app, config, lib, Gemfile or .ruby-version changes")
      expect(runner.calls).to be_empty
    end

    it "runs for app, config, lib, Gemfile, Gemfile.lock and .ruby-version changes" do
      %w[app/models/post.rb config/routes.rb lib/tasks/x.rake Gemfile Gemfile.lock .ruby-version].each do |file|
        expect(check([file]).status).to eq(:pass)
      end
      expect(runner.calls.size).to eq(6)
    end

    it "runs when a file Brakeman reads was deleted" do
      changes = instance_double(RailsAgentHarness::ChangedFiles, all_paths: [], deleted: %w[config/initializers/content_security_policy.rb])
      result = described_class.new(root: root, config: config, profile: build_profile, files: %w[README.md], runner: runner, changes: changes).call

      expect(result.status).to eq(:pass)
      expect(runner.calls.size).to eq(1)
    end
  end
end
