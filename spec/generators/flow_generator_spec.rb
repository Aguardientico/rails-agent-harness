# frozen_string_literal: true

require "generators/agent_harness/flow/flow_generator"
require "generators/agent_harness/install/install_generator"

RSpec.describe AgentHarness::Generators::FlowGenerator do
  around do |example|
    Dir.mktmpdir("agent_harness_flow") do |dir|
      @root = dir
      example.run
    end
  end

  attr_reader :root

  def generate(*args)
    output = StringIO.new
    original = $stdout
    $stdout = output
    described_class.start(args, destination_root: root, shell: Thor::Shell::Basic.new)
    output.string
  ensure
    $stdout = original
  end

  def map = RailsAgentHarness::FeatureMap.load(root)

  it "adds the flow to the installed feature map and an RSpec system spec that fails until written" do
    touch(root, "spec/rails_helper.rb")
    AgentHarness::Generators::InstallGenerator.start([], destination_root: root, shell: Thor::Shell::Basic.new)
    generate("checkout", "--as", "customer", "--goal", "Pays for the cart and sees the receipt",
      "--paths", "app/controllers/orders_controller.rb,app/views/orders/**/*")

    flow = map.flows.sole
    expect(flow.to_h).to eq(id: "checkout", name: "Checkout", as: "customer", goal: "Pays for the cart and sees the receipt",
      paths: ["app/controllers/orders_controller.rb", "app/views/orders/**/*"], tests: ["spec/system/checkout_spec.rb"])
    spec = File.read(File.join(root, "spec/system/checkout_spec.rb"))
    expect(spec).to include('RSpec.describe "Checkout flow", type: :system do', "driven_by(:rack_test)",
      'it "customer pays for the cart and sees the receipt" do', "raise \"Write the checkout flow")
    expect(File.read(File.join(root, "config/agent_harness_features.yml"))).to start_with("# The app's features from the user's point of view")
    expect(map.affected(["app/views/orders/show.html.erb"]).map(&:id)).to eq(["checkout"])
  end

  it "writes a Minitest system test and creates the map when missing" do
    touch(root, "test/test_helper.rb")
    generate("admin/sign_in", "--as", "admin")

    expect(map.flows.sole.tests).to eq(["test/system/admin/sign_in_test.rb"])
    expect(map.flows.sole.goal).to eq("TODO: what the admin wants and sees")
    test = File.read(File.join(root, "test/system/admin/sign_in_test.rb"))
    expect(test).to start_with(%(require "application_system_test_case"\n))
    expect(test).to include("class AdminSignInFlowTest < ApplicationSystemTestCase", "flunk")
    expect(File.read(File.join(root, "test/application_system_test_case.rb"))).to eq(<<~RUBY)
      require "test_helper"

      class ApplicationSystemTestCase < ActionDispatch::SystemTestCase
        driven_by :rack_test
      end
    RUBY
  end

  it "leaves the app's own application_system_test_case.rb alone and writes none for RSpec" do
    touch(root, "test/test_helper.rb")
    touch(root, "test/application_system_test_case.rb", "# the app's\n")
    generate("sign_in")
    expect(File.read(File.join(root, "test/application_system_test_case.rb"))).to eq("# the app's\n")

    touch(root, "spec/rails_helper.rb")
    generate("sign_up")
    expect(File).to exist(File.join(root, "spec/system/sign_up_spec.rb"))
  end

  it "refuses to write a flow whose test could not load: no Capybara or no rails_helper" do
    touch(root, "test/test_helper.rb")
    touch(root, "Gemfile.lock", "GEM\n  remote: https://rubygems.org/\n  specs:\n    rspec-rails (8.0.2)\n    capybara-screenshot (1.0.26)\n")
    expect { generate("sign_in") }.to raise_error(SystemExit)
    expect(File).not_to exist(File.join(root, "config/agent_harness_features.yml"))

    touch(root, "Gemfile.lock", "GEM\n  remote: https://rubygems.org/\n  specs:\n    capybara (3.40.0)\n    rspec-rails (8.0.2)\n")
    expect { generate("sign_in") }.to raise_error(SystemExit)
    expect(File).not_to exist(File.join(root, "config/agent_harness_features.yml"))

    touch(root, "spec/rails_helper.rb")
    generate("sign_in")
    expect(map.flows.sole.tests).to eq(["spec/system/sign_in_spec.rb"])
  end

  it "keeps the commas of brace globs and character classes in --paths" do
    touch(root, "spec/rails_helper.rb")
    generate("users", "--paths", "app/views/users/{new,edit}.html.erb,app/models/user.rb, app/views/[},a]/*", "lib/x.rb")

    expect(map.flows.sole.paths).to eq(["app/views/users/{new,edit}.html.erb", "app/models/user.rb", "app/views/[},a]/*", "lib/x.rb"])
    expect(map.affected(["app/views/users/edit.html.erb"]).map(&:id)).to eq(["users"])
  end

  it "appends to existing flows and refuses a duplicate id" do
    touch(root, "spec/rails_helper.rb")
    generate("sign_in")
    generate("sign_up")
    expect(map.flows.map(&:id)).to eq(%w[sign-in sign-up])

    expect { generate("sign_in") }.to raise_error(SystemExit)
    expect(map.flows.size).to eq(2)
  end

  it "writes nothing when the flow can't be appended to the map" do
    touch(root, "spec/rails_helper.rb")
    touch(root, "config/agent_harness_features.yml", "flows:\n  - id: a\n    name: A\n    goal: G\n    tests: [spec/system/a_spec.rb]\nversion: 1\n")

    expect { generate("sign_in") }.to raise_error(SystemExit)
    expect(File).not_to exist(File.join(root, "spec/system/sign_in_spec.rb"))
    expect(map.flows.map(&:id)).to eq(["a"])
  end

  it "renders roles with quotes as valid Ruby" do
    touch(root, "spec/rails_helper.rb")
    generate("quote", "--as", 'a "power" user', "--goal", 'Says "hi"')

    code = File.read(File.join(root, "spec/system/quote_spec.rb"))
    expect { RubyVM::InstructionSequence.compile(code) }.not_to raise_error
    expect(code).to include('raise "Write the quote flow: act as the a \\"power\\" user and assert what they see"')
  end

  it "refuses an existing test file and an app without a test framework" do
    expect { generate("sign_in") }.to raise_error(SystemExit)
    expect(File).not_to exist(File.join(root, "config/agent_harness_features.yml"))

    touch(root, "spec/rails_helper.rb")
    touch(root, "spec/system/sign_in_spec.rb", "# existing\n")
    expect { generate("sign_in") }.to raise_error(SystemExit)
    expect(File.read(File.join(root, "spec/system/sign_in_spec.rb"))).to eq("# existing\n")
    expect(File).not_to exist(File.join(root, "config/agent_harness_features.yml"))
  end

  it "accepts an empty flow list followed by a comment" do
    touch(root, "spec/rails_helper.rb")
    touch(root, "config/agent_harness_features.yml", "flows: [] # add flows below\n")
    generate("sign_in")

    expect(map.flows.map(&:id)).to eq(["sign-in"])
  end

  it "refuses to touch an invalid feature map" do
    touch(root, "config/agent_harness_features.yml", "flows: nope\n")

    expect { generate("sign_in") }.to raise_error(SystemExit)
    expect(File.read(File.join(root, "config/agent_harness_features.yml"))).to eq("flows: nope\n")
  end
end
