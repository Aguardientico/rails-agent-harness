# frozen_string_literal: true

require "rails_agent_harness/checks"
require "rails_agent_harness/changed_files"

RSpec.describe RailsAgentHarness::Checks::Boot do
  around do |example|
    Dir.mktmpdir("agent_harness_boot") do |dir|
      @root = dir
      example.run
    end
  end

  attr_reader :root

  let(:runner) { AgentCheckHelper::FakeRunner.new }
  let(:config) { load_config(root) }

  def check(files, runner: self.runner, config: self.config)
    described_class.new(root: root, config: config, profile: build_profile, files: files, runner: runner).call
  end

  it "is verify-only" do
    expect(described_class.verify_only?).to be(true)
  end

  it "skips when disabled" do
    touch(root, "bin/rails", executable: true)
    config = load_config(root, "checks:\n  boot:\n    enabled: false\n")

    expect(check(["app/models/user.rb"], config: config))
      .to have_attributes(status: :skip, summary: "disabled in config/agent_harness.yml")
    expect(runner.calls).to be_empty
  end

  it "skips when there are no relevant changes" do
    touch(root, "bin/rails", executable: true)

    expect(check(%w[spec/models/user_spec.rb my/app/user.rb db_notes.txt Gemfile.bak config.ru.bak]))
      .to have_attributes(status: :skip, summary: "no app, config, lib or Gemfile changes")
    expect(runner.calls).to be_empty
  end

  it "runs for a change that only deletes app files" do
    touch(root, "bin/rails", executable: true)
    changes = instance_double(RailsAgentHarness::ChangedFiles, all_paths: [], deleted: ["app/models/legacy.rb"])
    result = described_class.new(root: root, config: config, profile: build_profile, files: [], runner: runner, changes: changes).call

    expect(result.status).to eq(:pass)
    expect(runner.calls).to eq([%w[bin/rails zeitwerk:check]])
  end

  it "runs when an app file only changed type" do
    touch(root, "bin/rails", executable: true)
    with_git_repo("app/models/user.rb" => "class User; end\n") do |repo|
      File.delete(File.join(repo, "app/models/user.rb"))
      File.symlink("nowhere.rb", File.join(repo, "app/models/user.rb"))
      changes = RailsAgentHarness::ChangedFiles.new(repo, base_branch: "main")
      result = described_class.new(root: root, config: config, profile: build_profile, files: changes.list, runner: runner, changes: changes).call

      expect(changes.list).to be_empty
      expect(result.status).to eq(:pass)
      expect(runner.calls).to eq([%w[bin/rails zeitwerk:check]])
    end
  end

  it "skips without an executable bin/rails when no command is configured" do
    files = ["app/models/user.rb"]

    expect(check(files)).to have_attributes(status: :skip, summary: "bin/rails not found")

    touch(root, "bin/rails")
    expect(check(files)).to have_attributes(status: :skip, summary: "bin/rails not found")
    expect(runner.calls).to be_empty
  end

  %w[app/models/user.rb config/routes.rb lib/tasks/app.rake db/schema.rb Gemfile Gemfile.lock config.ru].each do |file|
    it "runs the default eager-load check when #{file} changes" do
      touch(root, "bin/rails", executable: true)

      expect(check([file])).to have_attributes(status: :pass, summary: "app boots (eager load)")
      expect(runner.calls).to eq([%w[bin/rails zeitwerk:check]])
    end
  end

  it "runs the configured command without requiring bin/rails" do
    config = load_config(root, <<~YAML)
      checks:
        boot:
          command: bin/app-check --label "eager load"
    YAML

    expect(check(["lib/app.rb"], config: config)).to have_attributes(status: :pass, summary: "app boots (eager load)")
    expect(runner.calls).to eq([["bin/app-check", "--label", "eager load"]])
  end

  it "reports the exit status and configured tail of command output" do
    touch(root, "bin/rails", executable: true)
    config = load_config(root, "max_output_lines: 2\n")
    runner = AgentCheckHelper::FakeRunner.new(output: "checking\nexpected constant User\n\napp/models/user.rb\n", exit_status: 2)

    expect(check(["app/models/user.rb"], runner: runner, config: config)).to have_attributes(
      status: :fail, summary: "exit status 2", details: ["expected constant User", "app/models/user.rb"]
    )
  end
end
