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
  let(:skip_message) { "skipped or pending test; make it run and pass, or delete it and write why in the commit" }
  let(:focus_message) { "focused test; focus keeps the rest of the suite from running, remove it" }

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
      it("works", retry: false) {}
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
      it "works", retry: 2 do end
      it("works", :retry => 2) {}
      include RSpec::Retry
      require "rspec/retry"
      include Minitest::Retry
      require "minitest/retry"
    RUBY

    expect(check([file])).to have_attributes(status: :fail, summary: "6 problems",
      details: (1..6).map { |line| "#{file}:#{line}: #{retry_message}" })
  end

  it "ignores retry options outside RSpec metadata, percent literals, heredocs and trailing comments" do
    file = "spec/jobs/sync_job_spec.rb"
    touch(root, file, <<~RUBY)
      require "rails_helper" # require "rspec/retry" was removed
      sidekiq_options retry: 5
      expect(SyncJob.sidekiq_options).to include(retry: 3)
      it("keeps the retries") { expect(job).to have_attributes(retry: 3) }
      it "keeps the retries" do expect(options).to eq(:retry => 3) end
      source = %q{sleep 1}
      names = %w[sleep retry]
      text = <<~TEXT
        sleep 1
        it "works", retry: 2
      TEXT
      job.sleep_time = 1
      require "rails_helper"; expect(path).to eq("rspec/retry")
      config.it "works", retry: 2
      it("pending") {}; Worker.sidekiq_options retry: 5
      def it(name, retry: 2) = name
    RUBY

    expect(check([file])).to have_attributes(status: :pass, details: [])
  end

  it "still flags sleeps in interpolation and retry metadata on groups" do
    file = "spec/system/flaky_spec.rb"
    touch(root, file, <<~'RUBY')
      RSpec.describe "Flaky", retry: 3 do
        puts "waited #{sleep 1}"
        specify("works", retry: 2) { visit root_path }
        it("works", {retry: 2}) { visit root_path }
        it "works",
          :js,
          retry: 3 do
          expect(retry: 4).to be_present
        end
        require("minitest/retry")
      end
    RUBY

    expect(check([file])).to have_attributes(status: :fail, summary: "6 problems",
      details: ["#{file}:1: #{retry_message}", "#{file}:2: #{sleep_message}", "#{file}:3: #{retry_message}",
        "#{file}:4: #{retry_message}", "#{file}:7: #{retry_message}", "#{file}:10: #{retry_message}"])
  end

  it "flags skipped, pending and focused RSpec examples and groups" do
    file = "spec/system/checkout_spec.rb"
    touch(root, file, <<~RUBY)
      RSpec.xdescribe "Checkout" do
        xit "pays" do end
        xspecify("pays") { }
        xcontext "as a guest" do
        fit "pays" do end
        fdescribe Cart do
        fcontext "empty" do
        it "is pending because it has no body"
        it :pays
        example "pays"
        example("refunds")
        it("is pending too")
        specify "has no body either", :js
        skip "pays later" do end
        pending "pays one day" do end
      end
    RUBY
    messages = [skip_message] * 4 + [focus_message] * 3 + [skip_message] * 8

    expect(check([file])).to have_attributes(status: :fail, summary: "15 problems",
      details: messages.each_with_index.map { |message, index| "#{file}:#{index + 1}: #{message}" })
  end

  it "flags skip and pending calls in RSpec and Minitest, and minitest-focus" do
    file = "test/system/checkout_test.rb"
    touch(root, file, <<~RUBY)
      class CheckoutTest < ApplicationSystemTestCase
        focus
        test "pays" do
          skip
        end
        def test_refund; skip("later"); end
        test("guest") { skip "no guests yet" }
        it "pays" do
          pending "the gateway"
          skip if ENV["CI"]
          pending unless ready?
        end
        before { skip "broken on CI" }
        focus; test "x" do end
      end
    RUBY

    expect(check([file])).to have_attributes(status: :fail, summary: "9 problems",
      details: ["#{file}:2: #{focus_message}", "#{file}:4: #{skip_message}", "#{file}:6: #{skip_message}", "#{file}:7: #{skip_message}",
        "#{file}:9: #{skip_message}", "#{file}:10: #{skip_message}", "#{file}:11: #{skip_message}", "#{file}:13: #{skip_message}",
        "#{file}:14: #{focus_message}"])
  end

  it "flags skip, pending and focus metadata on examples and groups, on the line that adds it" do
    file = "spec/models/cart_spec.rb"
    touch(root, file, <<~RUBY)
      RSpec.describe Cart, :focus do
        it "adds", :skip do end
        it "adds", skip: "flaky" do end
        it("adds", pending: true) { }
        it "adds", :pending => "soon" do end
        it "adds", :focus => true do end
        it("adds", {focus: true}) { }
        context "empty", :js, :skip do
        it "adds",
          :js,
          skip: "on another line" do
        end
        describe "totals", focus: true, skip: true do
      end
    RUBY

    expect(check([file])).to have_attributes(status: :fail, summary: "11 problems",
      details: ["#{file}:1: #{focus_message}", "#{file}:2: #{skip_message}", "#{file}:3: #{skip_message}", "#{file}:4: #{skip_message}",
        "#{file}:5: #{skip_message}", "#{file}:6: #{focus_message}", "#{file}:7: #{focus_message}", "#{file}:8: #{skip_message}",
        "#{file}:11: #{skip_message}", "#{file}:13: #{focus_message}", "#{file}:13: #{skip_message}"])
  end

  it "leaves alone tests that run and code that only looks like skipping" do
    file = "spec/models/cart_spec.rb"
    touch(root, file, <<~RUBY)
      # xit "commented out"
      RSpec.describe Cart do
        it { is_expected.to be_valid }
        it "adds", skip: false do end
        it "adds", focus: nil, pending: false do end
        it "adds", :focus => false do end
        it "adds", with: {skip: true} do end
        it "adds", build(:cart, pending: true) do end
        it "adds", tags: [:skip, :focus] do end
        it "adds", data: {skip: true, focus: true}, meta: build(:x, pending: true) do end
        example "application/json", :created, {id: 1}
        it(:skip) { expect(order).to be_valid }
        describe :pending do end
        context :focus do end
        fit = model.fit training
        expect(model&.fit(samples)).to be_valid
        cart&.skip
        example "application/json", :created
        example("pays") { }
        it :focus do end
        it "takes a block", &examples
        it("takes a block", &examples)
        it "mentions skip, pending, xit and fit" do
          expect(page).to have_content("skip pending xit fit focus")
          totals = prices.map { it * 2 }
          skip = cart.skip
          pending = orders.pending
          focus = page.find("input").focus
          cart.skip
          Cart.pending.each { |cart| cart.focus }
          foo(skip, pending, focus)
          duration = 1 if pending
          options = {skip: true, pending: true, focus: true}
          record.update(skip: true)
          text = <<~TEXT
            xit "in a heredoc"
            skip
          TEXT
        end
        def skip(reason) = reason
        def fit(shape) = shape
        fit = shapes.first
        config.filter_run_when_matching :focus
        skip_callback :save, :before, :touch
        pending_orders
      end
    RUBY
    touch(root, "spec/factories/orders.rb", "FactoryBot.define do
  factory :order do
    pending { true }
    skip { false }
  end
end
")

    expect(check([file, "spec/factories/orders.rb"])).to have_attributes(status: :pass, details: [])
  end

  it "finds metadata after a hash argument and examples described without a string" do
    file = "spec/models/cart_spec.rb"
    touch(root, file, <<~RUBY)
      it "pays", data: {kind: :card}, focus: true do
      end
      it(description)
      it description
      it description do
      end
      it "retries", data: {kind: :card}, retry: 2 do
      end
      it("pays", :js, {skip: true}) { }
      [1].each { it }
      fdescribe described_class do
      end
      describe described_class, focus: true do
      end
      RSpec.xdescribe described_class do
      end
      it("pays", {:pending => "soon"}) { }
    RUBY

    expect(check([file])).to have_attributes(status: :fail, summary: "9 problems",
      details: ["#{file}:1: #{focus_message}", "#{file}:3: #{skip_message}", "#{file}:4: #{skip_message}", "#{file}:7: #{retry_message}", "#{file}:9: #{skip_message}",
        "#{file}:11: #{focus_message}", "#{file}:13: #{focus_message}", "#{file}:15: #{skip_message}", "#{file}:17: #{skip_message}"])
  end

  it "reports an example left without a body when any line of its declaration changed" do
    file = "spec/models/cart_spec.rb"
    with_git_repo(file => "it \"pays\",\n  :js do\nend\nit \"old\"\n") do |dir|
      touch(dir, file, "it \"pays\",\n  :js\nit \"old\"\n")
      changes = RailsAgentHarness::ChangedFiles.new(dir, base_branch: "main")

      expect(check(changes.list, root: dir, changes: changes)).to have_attributes(
        status: :fail, summary: "1 problem", details: ["#{file}:1: #{skip_message}"]
      )
    end
  end

  it "only reports the skips a change adds" do
    file = "spec/models/cart_spec.rb"
    with_git_repo(file => "xit \"old\" do\nend\nit \"runs\" do\nend\n") do |dir|
      touch(dir, file, "xit \"old\" do\nend\nit \"runs\", :skip do\nend\nit \"new\"\n")
      changes = RailsAgentHarness::ChangedFiles.new(dir, base_branch: "main")

      expect(check(changes.list, root: dir, changes: changes)).to have_attributes(
        status: :fail, summary: "2 problems", details: ["#{file}:3: #{skip_message}", "#{file}:5: #{skip_message}"]
      )
    end
  end

  it "reports a test file that can't be tokenized, without raising" do
    touch(root, "spec/broken_spec.rb", "# encoding: no-such-encoding\nsleep 1\n")

    expect(check(["spec/broken_spec.rb"])).to have_attributes(status: :fail, summary: "1 problem",
      details: [a_string_starting_with("spec/broken_spec.rb: can't be read as Ruby (unknown encoding name")])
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
