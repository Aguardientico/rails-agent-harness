# frozen_string_literal: true

require "yaml"

RSpec.describe ".github/workflows/ci.yml" do
  subject(:workflow) { YAML.load_file(File.join(DummyAppHelper::GEM_ROOT, ".github/workflows/ci.yml")) }

  let(:triggers) { workflow.fetch(true) }
  let(:test_job) { workflow["jobs"]["test"] }

  def expand_matrix(matrix)
    axes = matrix.except("include", "exclude")
    jobs = axes.values.first.product(*axes.values.drop(1)).map { |combo| axes.keys.zip(combo).to_h }
    jobs + matrix.fetch("include", []).reject do |extra|
      jobs.any? { |job| extra.all? { |key, value| job[key] == value } }
    end
  end

  it "runs on pushes to main and on pull requests" do
    expect(triggers["push"]).to eq("branches" => ["main"])
    expect(triggers).to have_key("pull_request")
  end

  it "gives the workflow token read-only access" do
    expect(workflow["permissions"]).to eq("contents" => "read")
  end

  it "cancels superseded pull request builds but not pushes to main" do
    expect(workflow["concurrency"]).to eq(
      "group" => "${{ github.workflow }}-${{ github.ref }}",
      "cancel-in-progress" => "${{ github.event_name == 'pull_request' }}"
    )
  end

  it "pins the latest Ruby to 4.0.10 in .ruby-version" do
    expect(File.read(File.join(DummyAppHelper::GEM_ROOT, ".ruby-version")).strip).to eq("4.0.10")
  end

  it "lints with standardrb on the latest Ruby" do
    lint = workflow["jobs"]["lint"]
    setup = lint["steps"].find { |step| step["uses"] == "ruby/setup-ruby@v1" }

    expect(setup["with"]).to include("ruby-version" => ".ruby-version", "bundler-cache" => true)
    expect(lint["steps"].map { |step| step["run"] }).to include("bundle exec standardrb")
  end

  it "tests Ruby 3.3/3.4/4.0 on Rails main and 8.1, all required" do
    jobs = expand_matrix(test_job["strategy"]["matrix"])

    expect(test_job["strategy"]["fail-fast"]).to be(false)
    expect(jobs).to contain_exactly(
      {"ruby" => "3.3", "rails" => "main"},
      {"ruby" => "3.4", "rails" => "main"},
      {"ruby" => "4.0", "rails" => "main"},
      {"ruby" => "3.3", "rails" => "8.1"},
      {"ruby" => "3.4", "rails" => "8.1"},
      {"ruby" => "4.0", "rails" => "8.1"}
    )
    expect(test_job).not_to have_key("continue-on-error")
    expect(test_job["env"]).to eq("RAILS_VERSION" => "${{ matrix.rails }}")
    expect(test_job["name"]).to eq("Ruby ${{ matrix.ruby }} / Rails ${{ matrix.rails }}")
    expect(test_job["steps"].map { |step| step["run"] }).to include("bundle exec rspec")
  end

  it "runs the demo on the latest Ruby / Rails main" do
    demo = workflow["jobs"]["demo"]
    setup = demo["steps"].find { |step| step["uses"] == "ruby/setup-ruby@v1" }

    expect(demo["env"]).to eq("RAILS_VERSION" => "main")
    expect(setup["with"]).to include("ruby-version" => ".ruby-version", "bundler-cache" => true)
    expect(demo["steps"].map { |step| step["run"] }).to include("demo/run")
  end

  it "builds the gem and requires its file list to be exactly the tracked files" do
    steps = workflow["jobs"]["build"]["steps"]
    list = steps.find { |step| step["name"] == "List the packaged and the tracked files" }

    expect(steps.map { |step| step["run"] }).to include("gem build rails_agent_harness.gemspec", "diff tracked.txt packaged.txt")
    expect(list["shell"]).to eq("bash")
    expect(list["run"].lines.map(&:strip)).to eq([
      "set -euo pipefail",
      "tar -xOf rails_agent_harness-*.gem data.tar.gz > data.tar.gz",
      "tar -tzf data.tar.gz | sort > packaged.txt",
      "git ls-files lib LICENSE.txt README.md CHANGELOG.md | sort > tracked.txt",
      "test -s packaged.txt",
      "test -s tracked.txt",
      "cat packaged.txt"
    ])
  end

  it "has no job or step that may fail without failing the workflow" do
    source = File.read(File.join(DummyAppHelper::GEM_ROOT, ".github/workflows/ci.yml"))

    expect(source).not_to match(/continue-on-error|\|\| true|allowed to fail/)
    expect(workflow["jobs"].values.flat_map { |job| job["steps"] }.filter_map { |step| step["run"] }).to all(satisfy { |run| !run.lstrip.start_with?("!") })
  end

  it "installs the packaged gem into fresh Rails 8.1 and Rails main apps on Ruby 4.0" do
    smoke = workflow["jobs"]["smoke"]
    setup = smoke["steps"].find { |step| step["uses"] == "ruby/setup-ruby@v1" }

    expect(smoke["strategy"]["matrix"]).to eq("rails" => ["8.1", "main"])
    expect(smoke["env"]).to eq("RAILS_VERSION" => "${{ matrix.rails }}")
    expect(setup["with"]).to eq("ruby-version" => ".ruby-version")
    expect(smoke["steps"].map { |step| step["run"] }).to include("script/smoke_packaged_gem")
  end

  it "runs the generated flow tests of both frameworks in the smoke app" do
    script = File.read(File.join(DummyAppHelper::GEM_ROOT, "script/smoke_packaged_gem"))

    expect(script).to include("bin/rails test", "bundle exec rspec", "rspec:install", "failing: %w[tests flows]", "failing: []")
  end

  it "requires every check, Brakeman included, to run in the smoke app and asserts verify's exit status" do
    script = File.read(File.join(DummyAppHelper::GEM_ROOT, "script/smoke_packaged_gem"))

    expect(script).to include("RAN = %w[rubocop brakeman tests boot flows].freeze", "expect: failing.empty? ? 0 : 1", "failed == failing",
      "skipped = RAN.reject { |name| %w[pass fail].include?(statuses[name]) }", "unless skipped.empty?")
    expect(script).not_to match(/except\(|expect: nil/)
  end

  it "only tests Ruby versions the gemspec allows" do
    spec = Dir.chdir(DummyAppHelper::GEM_ROOT) { Gem::Specification.load("rails_agent_harness.gemspec") }

    test_job["strategy"]["matrix"]["ruby"].each do |ruby|
      expect(spec.required_ruby_version).to be_satisfied_by(Gem::Version.new(ruby))
    end
  end
end
