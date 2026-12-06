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

  let(:runner) { AgentCheckHelper::FakeRunner.new(output: "Finished in 0.5 seconds\n1 example, 0 failures\n") }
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

  it "fails when a flow is affected and there is nothing to run its tests with" do
    write_map(flow)
    touch(root, "spec/system/sign_in_spec.rb")
    profile = build_profile(test_framework: :none)

    expect(check(["app/views/sessions/new.html.erb"], profile: profile)).to have_attributes(
      status: :fail, summary: "no test framework detected to run 1 flow (sign-in); install RSpec or Minitest, or set checks.flows.command in config/agent_harness.yml"
    )
    expect(check(["app/models/user.rb"], profile: profile)).to have_attributes(status: :skip, summary: "no flow affected")
    expect(runner.calls).to be_empty

    config = load_config(root, "checks:\n  flows:\n    command: bin/flow-tests\n")
    expect(check(["app/views/sessions/new.html.erb"], profile: profile, config: config).status).to eq(:pass)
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

  it "runs each affected flow test once, on its own, in map order using bundle exec rspec" do
    second = flow.merge("id" => "register", "paths" => ["app/views/users"], "tests" => %w[spec/system/register_spec.rb spec/system/sign_in_spec.rb])
    write_map(flow, second)
    touch(root, "spec/system/sign_in_spec.rb")
    touch(root, "spec/system/register_spec.rb")

    expect(check(%w[app/views/users/new.html.erb app/views/sessions/new.html.erb config/routes.rb])).to have_attributes(
      status: :pass, summary: "2 flows (sign-in, register), 2 test files, 2 examples ran"
    )
    expect(runner.calls).to eq([%w[bundle exec rspec spec/system/sign_in_spec.rb], %w[bundle exec rspec spec/system/register_spec.rb]])
  end

  it "runs a flow when its test itself changes and prefers executable bin/rspec" do
    write_map(flow)
    file = "spec/system/sign_in_spec.rb"
    touch(root, file)
    touch(root, "bin/rspec", executable: true)

    expect(check([file])).to have_attributes(status: :pass, summary: "1 flow (sign-in), 1 test file, 1 example ran")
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
      status: :fail, summary: "1 problem", details: [failure]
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
      status: :fail, summary: "2 problems",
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
      status: :fail, summary: "2 problems", details: ["#{file}: exit status 2", "could not load tests"]
    )
  end

  describe "proof that an example ran" do
    # One canned result per test file, in the order the files run.
    def sequence(*outputs)
      results = outputs.map { |output, status| RailsAgentHarness::CommandRunner::Result.new(output: output, exit_status: status || 0, duration: 0.01) }
      runner = AgentCheckHelper::FakeRunner.new
      allow(runner).to receive(:call) { results.shift }
      runner
    end

    def flow_check(output, file: "spec/system/sign_in_spec.rb", profile: build_profile)
      write_map(flow.merge("tests" => [file]))
      touch(root, file)
      check([file], runner: AgentCheckHelper::FakeRunner.new(output: output), profile: profile)
    end

    it "fails an RSpec run that exits 0 without running an example" do
      file = "spec/system/sign_in_spec.rb"

      expect(flow_check("Finished in 0.1 seconds\n0 examples, 0 failures\n")).to have_attributes(
        status: :fail, summary: "1 problem",
        details: ["#{file}: no example ran (it has no examples, or all were filtered out); a flow test must run at least one example"]
      )
      expect(flow_check("All examples were filtered out\n\n0 examples, 0 failures\n").status).to eq(:fail)
      expect(flow_check("**\n\n2 examples, 0 failures, 2 pending\n")).to have_attributes(
        status: :fail, details: ["#{file}: no example ran (2 examples skipped or pending); a flow test must run at least one example"]
      )
      expect(flow_check("1 example, 0 failures, 1 pending\n").status).to eq(:fail)
      expect(flow_check(".*\n\n2 examples, 0 failures, 1 pending\n")).to have_attributes(status: :pass, summary: "1 flow (sign-in), 1 test file, 1 example ran")
      expect(flow_check("\e[32m3 examples, 0 failures\e[0m\n")).to have_attributes(status: :pass, summary: "1 flow (sign-in), 1 test file, 3 examples ran")
    end

    it "fails a Minitest run that exits 0 without running a test" do
      file = "test/system/sign_in_test.rb"
      minitest = build_profile(test_framework: :minitest)

      expect(flow_check("0 runs, 0 assertions, 0 failures, 0 errors, 0 skips\n", file: file, profile: minitest)).to have_attributes(
        status: :fail, details: ["#{file}: no example ran (it has no examples, or all were filtered out); a flow test must run at least one example"]
      )
      expect(flow_check("S\n\n1 runs, 0 assertions, 0 failures, 0 errors, 1 skips\n", file: file, profile: minitest)).to have_attributes(
        status: :fail, details: ["#{file}: no example ran (1 example skipped or pending); a flow test must run at least one example"]
      )
      expect(flow_check("2 runs, 3 assertions, 0 failures, 0 errors, 1 skips\n", file: file, profile: minitest))
        .to have_attributes(status: :pass, summary: "1 flow (sign-in), 1 test file, 1 example ran")
      expect(flow_check("Finished in 0.1s\n4 tests, 9 assertions, 0 failures, 0 errors, 0 skips\n", file: file, profile: minitest).summary).to end_with("4 examples ran")
    end

    it "fails when the output has no summary to count from, whatever the exit status says" do
      file = "spec/system/sign_in_spec.rb"

      ["", "ok\n", "all good: 12 examples\n"].each do |output|
        expect(flow_check(output)).to have_attributes(
          status: :fail, details: ["#{file}: the test command printed no RSpec or Minitest summary, so nothing shows that an example ran; make it print one"]
        )
      end
    end

    it "counts only a whole summary line, colours aside, or the summary of RSpec's JSON formatter" do
      file = "spec/system/sign_in_spec.rb"
      nothing = ["#{file}: no example ran (it has no examples, or all were filtered out); a flow test must run at least one example"]

      expect(flow_check("log: 1 example, 0 failures so far\n\n0 examples, 0 failures\n")).to have_attributes(status: :fail, details: nothing)
      expect(flow_check("DEBUG 3 runs, 3 assertions, 0 failures, 0 errors, 0 skips (cached)\n0 examples, 0 failures\n")).to have_attributes(status: :fail, details: nothing)
      expect(flow_check("2 examples, 0 failures, \e[33m2 pending\e[0m\n")).to have_attributes(
        status: :fail, details: ["#{file}: no example ran (2 examples skipped or pending); a flow test must run at least one example"]
      )
      expect(flow_check("1 example, 0 failures  \r\n").status).to eq(:pass)
      expect(flow_check("0 examples, 0 failures, 1 error occurred outside of examples\n").status).to eq(:fail)
      json = ->(examples, pending) { %({"examples":[],"summary":{"duration":0.1,"example_count":#{examples},"failure_count":0,"pending_count":#{pending},"errors_outside_of_examples_count":0},"summary_line":"x"}) }
      expect(flow_check(json.call(2, 1))).to have_attributes(status: :pass, summary: "1 flow (sign-in), 1 test file, 1 example ran")
      expect(flow_check(json.call(1, 1)).status).to eq(:fail)
      expect(flow_check(json.call(0, 0))).to have_attributes(status: :fail, details: nothing)
    end

    it "counts from the command's stdout only" do
      write_map(flow)
      touch(root, "spec/system/sign_in_spec.rb")
      runner = AgentCheckHelper::FakeRunner.new(output: "0 examples, 0 failures\n", stderr: "last run: 5 examples, 0 failures\n")

      expect(check(["spec/system/sign_in_spec.rb"], runner: runner).status).to eq(:fail)
      expect(runner.options).to eq([{separate_stderr: true}])
    end

    it "takes the fullest summary of a run split over several processes" do
      expect(flow_check("0 examples, 0 failures\n3 examples, 0 failures, 1 pending\n\n3 examples, 0 failures, 1 pending\n").summary).to end_with("2 examples ran")
    end

    it "requires it of every test file, so one flow that runs can't cover for another that doesn't" do
      second = flow.merge("id" => "register", "paths" => ["app/views/users"], "tests" => ["spec/system/register_spec.rb"])
      write_map(flow, second)
      touch(root, "spec/system/sign_in_spec.rb")
      touch(root, "spec/system/register_spec.rb")
      runner = sequence(["5 examples, 0 failures\n"], ["0 examples, 0 failures\n"])

      expect(check(%w[app/views/users/new.html.erb app/views/sessions/new.html.erb], runner: runner)).to have_attributes(
        status: :fail, summary: "1 problem",
        details: ["spec/system/register_spec.rb: no example ran (it has no examples, or all were filtered out); a flow test must run at least one example"]
      )
    end

    it "reports failing files and files that ran nothing together" do
      second = flow.merge("id" => "register", "paths" => ["app/views/users"], "tests" => ["spec/system/register_spec.rb"])
      write_map(flow, second)
      touch(root, "spec/system/sign_in_spec.rb")
      touch(root, "spec/system/register_spec.rb")
      failure = "rspec ./spec/system/sign_in_spec.rb:5 # Visitor signs in"
      runner = sequence(["#{failure}\n1 example, 1 failure\n", 1], ["1 example, 0 failures, 1 pending\n"])

      expect(check(%w[app/views/users/new.html.erb app/views/sessions/new.html.erb], runner: runner)).to have_attributes(
        status: :fail, summary: "2 problems",
        details: [failure, "spec/system/register_spec.rb: no example ran (1 example skipped or pending); a flow test must run at least one example"]
      )
    end
  end
end
