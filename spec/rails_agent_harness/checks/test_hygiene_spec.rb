# frozen_string_literal: true

require "rails_agent_harness/changed_files"
require "rails_agent_harness/checks"

RSpec.describe RailsAgentHarness::Checks::TestHygiene do
  around do |example|
    Dir.mktmpdir("agent_harness_test_hygiene") do |dir|
      @root = dir
      example.run
    end
  end

  attr_reader :root

  let(:runner) { AgentCheckHelper::FakeRunner.new }
  let(:sleep_message) do
    "sleep in a test; wait for a condition (Capybara matchers such as have_content/assert_text, perform_enqueued_jobs, travel_to) or fix the race"
  end
  let(:retry_message) { "retrying hides flaky tests; fix the root cause or delete the test and write why in the commit" }

  def check(files, root: self.root, changes: nil, config: load_config(root))
    described_class.new(root: root, config: config, profile: build_profile, files: files, runner: runner, changes: changes).call
  end

  it "runs outside verify mode" do
    expect(described_class.verify_only?).to be(false)
  end

  it "skips when disabled" do
    config = load_config(root, "checks:\n  test_hygiene:\n    enabled: false\n")

    expect(check(["test/system/sign_in_test.rb"], config: config))
      .to have_attributes(status: :skip, summary: "disabled in config/agent_harness.yml")
  end

  it "skips when there are no relevant changes" do
    files = %w[app/models/user.rb spec/fixtures/users.yml test/README.md vendor/Gemfile Gemfile.lock]
    files.each { |file| touch(root, file, "sleep 1\n") }

    expect(check(files)).to have_attributes(status: :skip, summary: "no changed test files")
    expect(runner.calls).to be_empty
  end

  it "flags sleeps with parentheses, whitespace and no argument in explicit files" do
    touch(root, "spec/support/wait.rb", "sleep(1)\nKernel.sleep 2\nsleep")
    touch(root, "test/test_helper.rb", "sleep\t0.1\n")

    expect(check(%w[spec/support/wait.rb test/test_helper.rb])).to have_attributes(
      status: :fail, summary: "4 problems",
      details: [
        "spec/support/wait.rb:1: #{sleep_message}",
        "spec/support/wait.rb:2: #{sleep_message}",
        "spec/support/wait.rb:3: #{sleep_message}",
        "test/test_helper.rb:1: #{sleep_message}"
      ]
    )
    expect(runner.calls).to be_empty
  end

  it "ignores comments, strings, similarly named methods and sleep symbols" do
    touch(root, "spec/example_spec.rb", <<~RUBY)
        # sleep 1, retry: 2
      sleep_until(5)
      oversleep 5
      :sleep
      duration = :sleep if pending
      it "works", retry: false
      it "wakes the device from sleep mode" do
      expect(page).to have_content('No sleep needed')
      assert_equal "retry: 3", output
      assert_includes source, "require 'rspec/retry'"
      run_suite # require "rspec/retry" was removed
      visit root_path # sleep here was flaky
    RUBY
    touch(root, "Gemfile", "# gem 'rspec-retry'\ngem 'rspec'\n")

    expect(check(%w[spec/example_spec.rb Gemfile])).to have_attributes(status: :pass, details: [])
  end

  it "flags retry metadata and helpers in test files" do
    file = "test/support/retries.rb"
    touch(root, file, <<~RUBY)
      it "works", retry: 2
      it "works", :retry => 2
      include RSpec::Retry
      require "rspec/retry"
      include Minitest::Retry
      require "minitest/retry"
    RUBY

    expect(check([file])).to have_attributes(status: :fail, summary: "6 problems",
      details: (1..6).map { |line| "#{file}:#{line}: #{retry_message}" })
  end

  it "checks the Gemfile for retry gems" do
    touch(root, "Gemfile", <<~RUBY)
      gem "rspec-retry"
      gem 'minitest-retry', require: false
      gem "rspec-retry-extra"
    RUBY

    expect(check(["Gemfile"])).to have_attributes(status: :fail, summary: "2 problems",
      details: ["Gemfile:1: #{retry_message}", "Gemfile:2: #{retry_message}"])
  end

  it "reports added lines and leaves untouched sleeps alone in a git repo" do
    file = "spec/system/sign_in_spec.rb"
    with_git_repo(file => "sleep(5)\nexpect(page).to have_content('Signed in')\n") do |dir|
      touch(dir, file, "sleep(5)\nexpect(page).to have_content('Welcome')\n")
      changes = RailsAgentHarness::ChangedFiles.new(dir, base_branch: "main")

      expect(check(changes.list, root: dir, changes: changes).status).to eq(:pass)

      touch(dir, file, "sleep(5)\nexpect(page).to have_content('Welcome')\nsleep(1)\n")
      expect(check(changes.list, root: dir, changes: changes)).to have_attributes(
        status: :fail, summary: "1 problem", details: ["#{file}:3: #{sleep_message}"]
      )
    end
  end

  it "checks every line of an untracked test in a git repo" do
    with_git_repo do |dir|
      file = "test/system/sign_in_test.rb"
      touch(dir, file, "assert_text 'Welcome'\nsleep 1\n")
      changes = RailsAgentHarness::ChangedFiles.new(dir, base_branch: "main")

      expect(check(changes.list, root: dir, changes: changes)).to have_attributes(
        status: :fail, summary: "1 problem", details: ["#{file}:2: #{sleep_message}"]
      )
    end
  end
end
