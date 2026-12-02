# frozen_string_literal: true

require "rails_agent_harness/checks"
require "rails_agent_harness/changed_files"

RSpec.describe RailsAgentHarness::Checks::Flows do
  around do |example|
    Dir.mktmpdir("agent_harness_flows") do |dir|
      @root = dir
      example.run
    end
  end

  attr_reader :root

  let(:runner) { AgentCheckHelper::FakeRunner.new }
  let(:config) { load_config(root) }
  let(:flow) do
    {
      "id" => "sign-in", "name" => "Sign in", "as" => "visitor", "goal" => "Lands on the dashboard",
      "paths" => ["app/views/sessions/**/*"], "tests" => ["spec/system/sign_in_spec.rb"]
    }
  end

  def check(files, runner: self.runner, profile: build_profile, config: self.config)
    described_class.new(root: root, config: config, profile: profile, files: files, runner: runner).call
  end

  def write_map(*flows)
    touch(root, RailsAgentHarness::FeatureMap::PATH, YAML.dump("flows" => flows))
  end

  it "is verify-only" do
    expect(described_class.verify_only?).to be(true)
  end

  it "fails when the change deletes an affected flow's test" do
    write_map(flow.merge("paths" => ["app/views/other/**/*"]))
    changes = instance_double(RailsAgentHarness::ChangedFiles, all_paths: [], deleted: ["spec/system/sign_in_spec.rb"])
    result = described_class.new(root: root, config: config, profile: build_profile, files: [], runner: runner, changes: changes).call

    expect(result).to have_attributes(status: :fail, summary: "1 missing flow test")
  end

  it "skips without a test framework or a configured command" do
    write_map(flow)
    touch(root, "spec/system/sign_in_spec.rb")

    expect(check(["app/views/sessions/new.html.erb"], profile: build_profile(test_framework: :none)))
      .to have_attributes(status: :skip, summary: "no test framework detected")
    expect(runner.calls).to be_empty
  end

  it "skips before reading the map when disabled" do
    touch(root, RailsAgentHarness::FeatureMap::PATH, "flows: [")
    config = load_config(root, "checks:\n  flows:\n    enabled: false\n")

    expect(check(["app/views/sessions/new.html.erb"], config: config))
      .to have_attributes(status: :skip, summary: "disabled in config/agent_harness.yml")
    expect(runner.calls).to be_empty
  end

  it "skips with a generator hint if the map is missing" do
    expect(check(["app/views/sessions/new.html.erb"])).to have_attributes(
      status: :skip, summary: "no config/agent_harness_features.yml (map user flows with bin/rails g agent_harness:flow)"
    )
    expect(runner.calls).to be_empty
  end

  it "skips when the map has no affected flows" do
    write_map(flow)

    expect(check(["app/models/user.rb"])).to have_attributes(status: :skip, summary: "no flow affected")
    expect(runner.calls).to be_empty
  end

  it "includes the number of unmapped user-facing files in the skip summary" do
    write_map(flow)

    expect(check(%w[config/routes.rb app/components/button.rb app/models/user.rb])).to have_attributes(
      status: :skip, summary: "no flow affected; 2 user-facing files in no flow", details: []
    )
    expect(runner.calls).to be_empty
  end

  it "returns an invalid map as a check failure" do
    touch(root, RailsAgentHarness::FeatureMap::PATH, "flows: false")

    expect(check(["app/views/sessions/new.html.erb"])).to have_attributes(
      status: :fail, summary: "config/agent_harness_features.yml: flows must be an array", details: []
    )
    expect(runner.calls).to be_empty
  end

  it "reports missing tests for affected flows before running any tests" do
    first = flow.merge("tests" => %w[spec/system/sign_in_spec.rb spec/system/invalid_password_spec.rb spec/system/disabled_spec.rb])
    second = flow.merge("id" => "register", "paths" => ["app/views/users"], "tests" => ["spec/system/register_spec.rb"])
    write_map(first, second)
    touch(root, "spec/system/sign_in_spec.rb")

    expect(check(["app/views/sessions/new.html.erb"])).to have_attributes(
      status: :fail, summary: "2 missing flow tests",
      details: [
        "flow sign-in: missing spec/system/invalid_password_spec.rb; write the test, or fix tests: in config/agent_harness_features.yml",
        "flow sign-in: missing spec/system/disabled_spec.rb; write the test, or fix tests: in config/agent_harness_features.yml"
      ]
    )
    expect(runner.calls).to be_empty
  end

  it "runs affected flow tests once in map order using bundle exec rspec" do
    second = flow.merge("id" => "register", "paths" => ["app/views/users"], "tests" => %w[spec/system/register_spec.rb spec/system/sign_in_spec.rb])
    write_map(flow, second)
    touch(root, "spec/system/sign_in_spec.rb")
    touch(root, "spec/system/register_spec.rb")

    expect(check(%w[app/views/users/new.html.erb app/views/sessions/new.html.erb config/routes.rb])).to have_attributes(
      status: :pass, summary: "2 flows (sign-in, register), 2 test files"
    )
    expect(runner.calls).to eq([%w[bundle exec rspec spec/system/sign_in_spec.rb spec/system/register_spec.rb]])
  end

  it "runs a flow when its test itself changes and prefers executable bin/rspec" do
    write_map(flow)
    file = "spec/system/sign_in_spec.rb"
    touch(root, file)
    touch(root, "bin/rspec", executable: true)

    expect(check([file])).to have_attributes(status: :pass, summary: "1 flow (sign-in), 1 test file")
    expect(runner.calls).to eq([["bin/rspec", file]])
  end

  it "falls back to checks.tests.command when checks.flows.command is null" do
    write_map(flow)
    file = "spec/system/sign_in_spec.rb"
    touch(root, file)
    config = load_config(root, "checks:\n  tests:\n    command: bin/test --fast\n")

    expect(check([file], config: config).status).to eq(:pass)
    expect(runner.calls).to eq([["bin/test", "--fast", file]])
  end

  it "uses checks.flows.command for the affected tests" do
    write_map(flow)
    file = "spec/system/sign_in_spec.rb"
    touch(root, file)
    touch(root, "bin/rspec", executable: true)
    config = load_config(root, <<~YAML)
      checks:
        tests:
          command: bin/mapped-tests
        flows:
          command: bin/flow-tests --label "user flows"
    YAML

    expect(check([file], config: config).status).to eq(:pass)
    expect(runner.calls).to eq([["bin/flow-tests", "--label", "user flows", file]])
  end

  it "formats RSpec failures like the mapped tests check" do
    write_map(flow)
    file = "spec/system/sign_in_spec.rb"
    touch(root, file)
    failure = "rspec ./#{file}:5 # Visitor signs in"
    runner = AgentCheckHelper::FakeRunner.new(output: "Failed examples:\n\n  #{failure}\n", exit_status: 1)

    expect(check([file], runner: runner)).to have_attributes(
      status: :fail, summary: "1 failure", details: [failure]
    )
  end

  it "runs Minitest with bin/rails test and formats failures like the mapped tests check" do
    file = "test/system/sign_in_test.rb"
    write_map(flow.merge("tests" => [file]))
    touch(root, file)
    output = <<~OUT
      Failure:
      SignInTest#test_signs_in [#{file}:5]:
      Expected the dashboard.

      Error:
      SignInTest#test_invalid_password:
      RuntimeError: sign-in failed

      bin/rails test #{file}:10
    OUT
    runner = AgentCheckHelper::FakeRunner.new(output: output, exit_status: 1)

    expect(check([file], runner: runner, profile: build_profile(test_framework: :minitest))).to have_attributes(
      status: :fail, summary: "2 failures",
      details: ["Failure: SignInTest#test_signs_in [#{file}:5]", "Error: SignInTest#test_invalid_password [#{file}:10]"]
    )
    expect(runner.calls).to eq([["bin/rails", "test", file]])
  end

  it "reports the exit status and output tail when no test failures can be parsed" do
    write_map(flow)
    file = "spec/system/sign_in_spec.rb"
    touch(root, file)
    runner = AgentCheckHelper::FakeRunner.new(output: "running\n\ncould not load tests\n", exit_status: 2)
    config = load_config(root, "max_output_lines: 1\n")

    expect(check([file], runner: runner, config: config)).to have_attributes(
      status: :fail, summary: "exit status 2", details: ["could not load tests"]
    )
  end
end
