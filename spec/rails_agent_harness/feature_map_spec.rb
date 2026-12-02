# frozen_string_literal: true

require "json"
require "rails_agent_harness/feature_map"

RSpec.describe RailsAgentHarness::FeatureMap do
  around do |example|
    Dir.mktmpdir("agent_harness_feature_map") do |dir|
      @root = dir
      example.run
    end
  end

  attr_reader :root

  let(:entry) do
    {
      "id" => "sign-in", "name" => "Sign in", "goal" => "Lands on the dashboard",
      "tests" => ["test/system/sign_in_test.rb"]
    }
  end

  def load_map(yaml)
    touch(root, described_class::PATH, yaml)
    described_class.load(root)
  end

  def load_entries(*entries)
    load_map(YAML.dump("flows" => JSON.parse(JSON.generate(entries))))
  end

  it "returns nil for a missing file" do
    expect(described_class.load(root)).to be_nil
  end

  ["", "# empty\n", "{}", "flows:\n", "flows: []\n"].each do |yaml|
    it "loads #{yaml.inspect} as an empty feature map" do
      expect(load_map(yaml).flows).to be_empty
    end
  end

  it "loads UTF-8 under a US-ASCII locale and ignores unknown keys" do
    map = with_c_locale do
      load_map(<<~YAML)
        ignored: true
        flows:
          - id: sign-in
            name: Iniciar sesión
            as: visitor
            goal: Lands on the dashboard
            paths:
              - app/controllers/sessions_controller.rb
            tests:
              - test/system/sign_in_test.rb
            ignored: true
      YAML
    end

    expect(map.flows).to eq([
      described_class::Flow.new(id: "sign-in", name: "Iniciar sesión", as: "visitor",
        goal: "Lands on the dashboard", paths: ["app/controllers/sessions_controller.rb"],
        tests: ["test/system/sign_in_test.rb"])
    ])
  end

  it "defaults absent paths to an empty array and as to nil" do
    expect(load_entries(entry).flows.first).to have_attributes(paths: [], as: nil)
    expect(load_entries(entry.merge("paths" => [], "as" => "")).flows.first).to have_attributes(paths: [], as: "")
  end

  {
    "[]" => /top level/,
    "null" => /top level/,
    "flows: false" => /flows must be an array/,
    "flows: {}" => /flows must be an array/,
    "flows: [null]" => /flow 1 must be a mapping/,
    "flows: [" => /invalid YAML/,
    "flows: &entries [*entries]" => /invalid YAML/,
    "flows: 2026-12-02" => /invalid YAML/
  }.each do |yaml, message|
    it "rejects #{yaml.inspect}" do
      expect { load_map(yaml) }.to raise_error(RailsAgentHarness::ConfigurationError,
        /\Aconfig\/agent_harness_features\.yml: .*#{message}/)
    end
  end

  %w[id name goal].each do |key|
    it "requires a non-empty string for #{key}" do
      error = /\Aconfig\/agent_harness_features\.yml: flow 1: #{key} must be a non-empty string/

      expect { load_entries(entry.except(key)) }.to raise_error(RailsAgentHarness::ConfigurationError, error)
      [nil, 1, ""].each do |value|
        expect { load_entries(entry.merge(key => value)) }.to raise_error(RailsAgentHarness::ConfigurationError, error)
      end
    end
  end

  it "requires as to be a string when present" do
    [nil, 1].each do |value|
      expect { load_entries(entry.merge("as" => value)) }.to raise_error(RailsAgentHarness::ConfigurationError,
        /\Aconfig\/agent_harness_features\.yml: flow 1: as must be a string/)
    end
  end

  %w[paths tests].each do |key|
    it "requires #{key} to be an array of non-empty strings" do
      [nil, "spec/system/sign_in_spec.rb", [1], [""]].each do |value|
        expect { load_entries(entry.merge(key => value)) }.to raise_error(RailsAgentHarness::ConfigurationError,
          /\Aconfig\/agent_harness_features\.yml: flow 1: #{key} must be .*array of non-empty strings/)
      end
    end
  end

  it "requires at least one test" do
    [entry.except("tests"), entry.merge("tests" => [])].each do |invalid_entry|
      expect { load_entries(invalid_entry) }.to raise_error(RailsAgentHarness::ConfigurationError,
        /\Aconfig\/agent_harness_features\.yml: flow 1: tests must be a non-empty array/)
    end
  end

  it "rejects duplicate ids" do
    expect { load_entries(entry, entry.merge("name" => "Another flow")) }.to raise_error(
      RailsAgentHarness::ConfigurationError, 'config/agent_harness_features.yml: duplicate flow id "sign-in"'
    )
  end

  it "matches literal files, directory paths and globs, returning affected flows in map order" do
    map = load_entries(
      entry.merge("paths" => %w[config/routes.rb app/views/sessions/**/* app/controllers/sessions]),
      entry.merge("id" => "register", "paths" => %w[app/components/forms/ app/views/users/{new,edit}.html.erb])
    )

    %w[config/routes.rb app/views/sessions/new.html.erb app/views/sessions/form/email.html.erb
      app/controllers/sessions/passwords_controller.rb].each do |file|
      expect(map.affected([file]).map(&:id)).to eq(%w[sign-in])
    end
    %w[app/components/forms/registration.rb app/views/users/new.html.erb app/views/users/edit.html.erb].each do |file|
      expect(map.affected([file]).map(&:id)).to eq(%w[register])
    end
    expect(map.affected(%w[app/controllers/sessions_backup.rb app/views/users/nested/new.html.erb])).to be_empty
    expect(map.affected(%w[app/views/users/new.html.erb config/routes.rb app/views/sessions/new.html.erb]).map(&:id))
      .to eq(%w[sign-in register])
  end

  it "limits a single-star glob to one path component" do
    map = load_entries(entry.merge("paths" => ["app/views/sessions/*"]))

    expect(map.affected(["app/views/sessions/new.html.erb"])).to eq(map.flows)
    expect(map.affected(["app/views/sessions/form/email.html.erb"])).to be_empty
  end

  it "treats glob paths as patterns without a literal directory fallback" do
    patterns = %w[app/views/users/{new,edit} app/components/card[12] app/views/sessions/form?]
    map = load_entries(entry.merge("paths" => patterns))

    %w[app/views/users/new app/components/card1 app/views/sessions/form2].each do |file|
      expect(map.affected([file])).to eq(map.flows)
    end
    expect(map.affected(patterns.map { |pattern| "#{pattern}/item.html.erb" })).to be_empty
  end

  it "matches an exact literal path containing a backslash" do
    path = "app/views/back\\slash.html.erb"
    map = load_entries(entry.merge("paths" => [path]))

    expect(map.affected([path])).to eq(map.flows)
  end

  it "uses exact test paths to identify affected flows" do
    map = load_entries(entry.merge("tests" => %w[test/system/sign_in_test.rb test/system/*.rb]))

    expect(map.affected(["test/system/sign_in_test.rb"])).to eq(map.flows)
    expect(map.affected(%w[test/system/register_test.rb test/system/sign_in_test.rb.bak])).to be_empty
  end

  it "returns only user-facing files outside every flow" do
    map = load_entries(entry.merge(
      "paths" => ["app/controllers/sessions_controller.rb", "app/views/sessions/**/*"],
      "tests" => ["app/components/test.rb"]
    ))
    unmapped = %w[
      app/controllers/users_controller.rb app/views/users/new.html.erb app/components/button.rb
      app/javascript/application.js app/assets/stylesheets/application.css config/routes.rb
    ]
    other = %w[
      app/controllers/sessions_controller.rb app/views/sessions/new.html.erb app/components/test.rb
      app/models/user.rb app/controllers_extra/other.rb config/routes.rb.bak lib/application.rb
    ]

    expect(map.unmapped(unmapped + other)).to eq(unmapped)
  end
end
