# frozen_string_literal: true

require "json"
require "rails_agent_harness/cli"

RSpec.describe RailsAgentHarness::CLI do
  around do |example|
    with_git_repo("app/models/post.rb" => "class Post; end\n") do |root|
      @root = root
      example.run
    end
  end

  attr_reader :root, :stdout, :stderr

  # Runs the CLI with a fake check registry so no real tools run.
  def run_cli(*argv, stdin: "", env: {"CLAUDE_PROJECT_DIR" => root})
    @stdout = StringIO.new
    @stderr = StringIO.new
    described_class.start(argv, stdin: StringIO.new(stdin), stdout: @stdout, stderr: @stderr, env: env)
  end

  def fake_check(name, status, details: [])
    calls = (@calls ||= [])
    Class.new(RailsAgentHarness::Checks::Base) do
      check_name name
      define_method(:call) do
        calls << [name, files]
        (status == :fail) ? failure("1 problem", details) : pass
      end
    end
  end

  def use_checks(*checks)
    allow(RailsAgentHarness::Checks).to receive(:registry).and_return(checks)
  end

  let(:calls) { @calls ||= [] }

  before { use_checks(fake_check("rubocop", :pass), fake_check("tests", :pass)) }

  describe "check mode" do
    it "checks the changed files and exits 0 when nothing failed" do
      touch(root, "app/models/post.rb", "class Post\nend\n")

      expect(run_cli).to eq(0)
      expect(stdout.string).to start_with("agent-check: PASS (rubocop, tests) - 1 file checked in")
      expect(calls).to eq([["rubocop", %w[app/models/post.rb]], ["tests", %w[app/models/post.rb]]])
    end

    it "exits 1 when a check failed" do
      use_checks(fake_check("rubocop", :fail, details: ["bad"]), fake_check("tests", :pass))

      expect(run_cli).to eq(1)
      expect(stdout.string).to include("agent-check: FAIL (rubocop)", "[rubocop] FAIL 1 problem", "  bad")
    end

    it "runs only the checks named with --only" do
      expect(run_cli("--only", "tests")).to eq(0)
      expect(calls.map(&:first)).to eq(%w[tests])
    end

    it "rejects unknown checks in --only" do
      expect(run_cli("--only", "nope")).to eq(1)
      expect(stderr.string).to include("unknown check: nope")
    end

    it "checks the files given with --files" do
      touch(root, "lib/x.rb", "x\n")

      run_cli("--files", "lib/x.rb,#{root}/app/models/post.rb,missing.rb")

      expect(calls.first).to eq(["rubocop", %w[lib/x.rb app/models/post.rb]])
      expect(stderr.string).to include("skipping missing.rb: no such file")
    end

    it "works out added files against --base when --files is given" do
      git(root, "checkout", "-q", "-b", "develop")
      touch(root, "db/migrate/add_x.rb", "class AddX < ActiveRecord::Migration[8.1]\nend\n")
      git(root, "add", "-A")
      git(root, "commit", "-q", "-m", "on develop")
      git(root, "checkout", "-q", "-b", "feature")
      use_checks(RailsAgentHarness::Checks::Migrations)

      run_cli("--files", "db/migrate/add_x.rb", "--base", "develop")
      expect(stdout.string).to start_with("agent-check: PASS")

      run_cli("--files", "db/migrate/add_x.rb", "--base", "main")
      expect(stdout.string).to include("db/migrate/add_x.rb: does not look generated")
    end

    it "falls back gracefully when --base doesn't resolve with --files" do
      use_checks(RailsAgentHarness::Checks::Migrations)
      touch(root, "db/migrate/20261030120000_add_x.rb", "class AddX < ActiveRecord::Migration[8.1]\nend\n")
      allow(RailsAgentHarness::ChangedFiles).to receive(:new).and_raise(RailsAgentHarness::Git::NotARepository, "not a git repository")

      expect(run_cli("--files", "db/migrate/20261030120000_add_x.rb", "--base", "nope")).to eq(1)
      expect(stdout.string).to include("migration added but db/schema.rb not updated")
      expect(stderr.string).to eq("agent-check: warning: --base nope: not a git repository; working out added files without it\n")
    end

    it "stops on a git failure instead of treating the base branch as missing" do
      use_checks(RailsAgentHarness::Checks::Migrations)
      touch(root, "db/migrate/20261030120000_add_x.rb", "class AddX < ActiveRecord::Migration[8.1]\nend\n")
      File.write(File.join(root, ".git/refs/heads/broken"), "#{"1" * 40}\n")

      [["--files", "db/migrate/20261030120000_add_x.rb", "--base", "broken"], ["--base", "broken"], ["verify", "--base", "broken"]].each do |argv|
        expect(run_cli(*argv)).to eq(1)
        expect(stderr.string).to eq("agent-check: RailsAgentHarness::Error: git: broken exists but is not a commit git can read (git fsck shows what is broken)\n")
        expect(stdout.string).to be_empty
      end
      expect(File).not_to exist(File.join(root, RailsAgentHarness::Evidence::PATH))
    end

    it "says when the base branch exists but shares no history with HEAD" do
      git(root, "checkout", "-q", "--orphan", "island")
      git(root, "commit", "-q", "--allow-empty", "-m", "island")

      expect(run_cli("--base", "main")).to eq(0)
      expect(stderr.string).to eq("agent-check: warning: --base main: main shares no history with HEAD; comparing against HEAD\n")
    end

    it "warns when --base doesn't exist in the repository" do
      touch(root, "app/models/post.rb", "class Post\nend\n")

      expect(run_cli("--base", "nope")).to eq(0)
      expect(stderr.string).to eq("agent-check: warning: --base nope: neither nope nor origin/nope exists; comparing against HEAD\n")
      expect(calls.first).to eq(["rubocop", %w[app/models/post.rb]])

      run_cli("--files", "app/models/post.rb", "--base", "nope")
      expect(stderr.string).to include("--base nope: neither nope nor origin/nope exists")

      run_cli("--base", "main")
      expect(stderr.string).to be_empty
    end

    it "diffs against --base" do
      git(root, "checkout", "-q", "-b", "feature")
      touch(root, "app/models/comment.rb", "x\n")
      git(root, "add", "-A")
      git(root, "commit", "-q", "-m", "comment")

      run_cli("--base", "feature")
      expect(calls.first).to eq(["rubocop", []])

      run_cli("--base", "main")
      expect(calls.last).to eq(["tests", %w[app/models/comment.rb]])
    end

    it "truncates output to max_output_lines unless --verbose" do
      use_checks(fake_check("rubocop", :fail, details: %w[l1 l2 l3]))
      load_config(root, "max_output_lines: 1\n")

      run_cli
      expect(stdout.string).to include("... 2 more lines (run bin/agent-check --verbose)")

      run_cli("--verbose")
      expect(stdout.string).to include("l3")
    end

    it "prints help and the version" do
      expect(run_cli("--help")).to eq(0)
      expect(stdout.string).to include("Usage: bin/agent-check [options]", "--only CHECKS", "hook pre-tool-use|pre-shell|post-tool-use|stop",
        "bin/agent-check verify [--base BRANCH]", "bin/agent-check stamp", "bin/agent-check review-context", "client-hook CLIENT pre|gate|post|stop")

      expect(run_cli("--version")).to eq(0)
      expect(stdout.string).to eq("agent-check #{RailsAgentHarness::VERSION}\n")
    end

    it "exits 1 on bad options" do
      expect(run_cli("--nope")).to eq(1)
      expect(stderr.string).to include("invalid option: --nope")
    end

    it "exits 1 with a one-line message on unexpected errors" do
      allow(RailsAgentHarness::Configuration).to receive(:load).and_raise(RuntimeError, "boom")

      expect(run_cli).to eq(1)
      expect(stderr.string).to eq("agent-check: RuntimeError: boom\n")
    end

    it "prefers an explicit root over CLAUDE_PROJECT_DIR" do
      @stdout = StringIO.new
      @stderr = StringIO.new
      status = described_class.start([], stdin: StringIO.new, stdout: @stdout, stderr: @stderr,
        env: {"CLAUDE_PROJECT_DIR" => "/nonexistent"}, root: root)

      expect(status).to eq(0)
      expect(stdout.string).to include("agent-check: PASS")
    end

    it "uses the git top level when CLAUDE_PROJECT_DIR is not set" do
      subdir = File.join(root, "app/models")
      Dir.chdir(subdir) { run_cli(env: {}) }

      expect(stdout.string).to include("agent-check: PASS")
    end
  end

  describe "hook post-tool-use" do
    def payload(file_path)
      JSON.generate("tool_name" => "Write", "tool_input" => {"file_path" => file_path})
    end

    it "runs only rubocop on the edited file and prints nothing on success" do
      expect(run_cli("hook", "post-tool-use", stdin: payload(File.join(root, "app/models/post.rb")))).to eq(0)

      expect(calls).to eq([["rubocop", %w[app/models/post.rb]]])
      expect(stdout.string + stderr.string).to be_empty
    end

    it "exits 2 with the report on stderr when rubocop fails" do
      use_checks(fake_check("rubocop", :fail, details: ["app/models/post.rb:1:1: C: Bad"]))

      expect(run_cli("hook", "post-tool-use", stdin: payload(File.join(root, "app/models/post.rb")))).to eq(2)
      expect(stderr.string).to include("[rubocop] FAIL", "app/models/post.rb:1:1: C: Bad")
      expect(stdout.string).to be_empty
    end

    it "accepts a root-relative file_path" do
      expect(run_cli("hook", "post-tool-use", stdin: payload("app/models/post.rb"))).to eq(0)
      expect(calls).to eq([["rubocop", %w[app/models/post.rb]]])
    end

    it "exits 0 for files outside the project and missing files" do
      expect(run_cli("hook", "post-tool-use", stdin: payload("/etc/hosts"))).to eq(0)
      expect(run_cli("hook", "post-tool-use", stdin: payload(File.join(root, "gone.rb")))).to eq(0)
      expect(calls).to be_empty
    end

    it "exits 1 with the reason on input it cannot read" do
      expect(run_cli("hook", "post-tool-use", stdin: "not json")).to eq(1)
      expect(stderr.string).to include("invalid hook input JSON", "post-tool-use hook failed")

      expect(run_cli("hook", "post-tool-use", stdin: "")).to eq(1)
      expect(run_cli("hook", "post-tool-use", stdin: "[]")).to eq(1)
      expect(stderr.string).to include("hook input is not a JSON object")
      expect(run_cli("hook", "post-tool-use", stdin: JSON.generate("tool_input" => {}))).to eq(1)
      expect(stderr.string).to include("no tool_input.file_path")
      expect(run_cli("hook", "post-tool-use", stdin: JSON.generate("tool_input" => "bad"))).to eq(1)
      expect(stderr.string).to include("no tool_input.file_path")
      expect(calls).to be_empty
    end

    it "exits 1 (never 2) on unexpected errors" do
      allow(RailsAgentHarness::Configuration).to receive(:load).and_raise(RailsAgentHarness::ConfigurationError, "bad config")

      expect(run_cli("hook", "post-tool-use", stdin: payload(File.join(root, "app/models/post.rb")))).to eq(1)
      expect(stderr.string).to include("bad config")
    end
  end

  describe "hook stop" do
    before { touch(root, "app/models/post.rb", "class Post\nend\n") }

    it "runs the full check and exits 0 when it passes" do
      expect(run_cli("hook", "stop", stdin: JSON.generate("stop_hook_active" => false))).to eq(0)
      expect(calls.map(&:first)).to eq(%w[rubocop tests])
      expect(stdout.string + stderr.string).to be_empty
    end

    it "exits 2 with the report on stderr when a check fails" do
      use_checks(fake_check("tests", :fail, details: ["rspec ./spec/x_spec.rb:1 # x"]))

      expect(run_cli("hook", "stop", stdin: "{}")).to eq(2)
      expect(stderr.string).to include("agent-check: FAIL (tests)", "rspec ./spec/x_spec.rb:1 # x")
    end

    it "exits 0 immediately when stop_hook_active is true" do
      use_checks(fake_check("tests", :fail))

      expect(run_cli("hook", "stop", stdin: JSON.generate("stop_hook_active" => true))).to eq(0)
      expect(calls).to be_empty
    end

    it "exits 1 with the reason on invalid input" do
      expect(run_cli("hook", "stop", stdin: "{")).to eq(1)
      expect(stderr.string).to include("invalid hook input JSON", "stop hook failed")
      expect(calls).to be_empty
    end
  end

  describe "hook pre-tool-use" do
    def payload(tool, file_path)
      JSON.generate("tool_name" => tool, "tool_input" => {"file_path" => file_path})
    end

    it "exits 2 with the reason on stderr when the guard blocks" do
      expect(run_cli("hook", "pre-tool-use", stdin: payload("Edit", File.join(root, "db/schema.rb")))).to eq(2)
      expect(stderr.string).to eq("db/schema.rb is generated by Rails. Do not edit it by hand: change the schema " \
        "with a migration (bin/rails g migration ...) and run bin/rails db:migrate.\n")

      expect(run_cli("hook", "pre-tool-use", stdin: payload("Write", File.join(root, "db/migrate/20990101000000_x.rb")))).to eq(2)
      expect(stderr.string).to start_with("Do not hand-write migration files.")
    end

    it "exits 0 silently when allowed" do
      expect(run_cli("hook", "pre-tool-use", stdin: payload("Write", File.join(root, "app/models/post.rb")))).to eq(0)
      expect(stdout.string + stderr.string).to be_empty
      expect(run_cli("hook", "pre-tool-use", stdin: JSON.generate("tool_name" => "Bash", "tool_input" => {"command" => "bin/rails g migration X"}))).to eq(0)
    end

    it "blocks the call (exit 2) with the reason when the guard cannot run" do
      expect(run_cli("hook", "pre-tool-use", stdin: "nope")).to eq(2)
      expect(stderr.string).to include("invalid hook input JSON", "blocked because the pre-tool-use guard could not run")

      expect(run_cli("hook", "pre-tool-use", stdin: "nope SECRET")).to eq(2)
      expect(stderr.string).not_to include("SECRET")

      expect(run_cli("hook", "pre-tool-use", stdin: JSON.generate("tool_input" => {"file_path" => "db/schema.rb"}))).to eq(2)
      expect(stderr.string).to include("no tool_name in hook input")

      ["", nil, 3].each do |path|
        expect(run_cli("hook", "pre-tool-use", stdin: payload("Write", path))).to eq(2)
        expect(stderr.string).to include("blocked because the pre-tool-use guard could not run (no tool_input.file_path in hook input)")
      end

      allow(RailsAgentHarness::Configuration).to receive(:load).and_raise(RailsAgentHarness::ConfigurationError, "bad config")
      expect(run_cli("hook", "pre-tool-use", stdin: payload("Edit", "app/models/post.rb"))).to eq(2)
      expect(stderr.string).to include("blocked because the pre-tool-use guard could not run (RailsAgentHarness::ConfigurationError: bad config)")
      expect(run_cli("hook", "pre-tool-use", stdin: payload("Read", "app/models/post.rb"))).to eq(0)
    end

    it "honors guards disabled in config" do
      load_config(root, "guards:\n  schema:\n    enabled: false\n")

      expect(run_cli("hook", "pre-tool-use", stdin: payload("Edit", File.join(root, "db/schema.rb")))).to eq(0)
    end
  end

  describe "hooks under LC_ALL=C" do
    def run_hook(event, payload, **options)
      reader, writer = IO.pipe
      writer.write(JSON.generate(payload))
      writer.close
      @stderr = StringIO.new
      with_c_locale do
        described_class.start(["hook", event], stdin: reader, stdout: StringIO.new, stderr: @stderr, env: {"CLAUDE_PROJECT_DIR" => root}, **options)
      end
    end

    it "handles a project path that is not ASCII, as the locale reports it" do
      app = touch(root, "josé/app/models/post.rb", "class Post; end\n").delete_suffix("/app/models/post.rb")
      git(app, "init", "-q")
      app_as_locale = String.new(app, encoding: Encoding::US_ASCII)
      schema = {"tool_name" => "Edit", "tool_input" => {"file_path" => File.join(app, "db/schema.rb")}}
      post = {"tool_name" => "Write", "tool_input" => {"file_path" => File.join(app, "app/models/post.rb")}}

      expect(run_hook("pre-tool-use", schema, root: app_as_locale)).to eq(2)
      expect(run_hook("pre-tool-use", schema, env: {"CLAUDE_PROJECT_DIR" => app_as_locale})).to eq(2)
      expect(Dir.chdir(app) { run_hook("pre-tool-use", schema, env: {}) }).to eq(2), stderr.string
      expect(run_hook("post-tool-use", post, root: app_as_locale)).to eq(0), stderr.string
      expect(calls).to eq([["rubocop", %w[app/models/post.rb]]])
    end

    before do
      touch(root, "app/models/café.rb", "# café\nclass Cafe; end\n")
      touch(root, "config/application.rb", "# café\n")
    end

    it "still blocks a guarded Write whose content is not ASCII" do
      payload = {"tool_name" => "Write", "tool_input" => {"file_path" => File.join(root, "db/schema.rb"), "content" => "# café"}}

      expect(run_hook("pre-tool-use", payload)).to eq(2)
      expect(stderr.string).to start_with("db/schema.rb is generated by Rails.")
    end

    it "checks an edited file with a non-ASCII name" do
      payload = {"tool_name" => "Write", "tool_input" => {"file_path" => File.join(root, "app/models/café.rb")}}

      expect(run_hook("post-tool-use", payload)).to eq(0), stderr.string
      expect(calls).to eq([["rubocop", %w[app/models/café.rb]]])
    end

    it "checks changed files with non-ASCII names on stop" do
      expect(run_hook("stop", {"stop_hook_active" => false})).to eq(0), stderr.string
      expect(calls.first).to eq(["rubocop", %w[app/models/café.rb config/application.rb]])
    end
  end

  describe "verify" do
    def slow_check(name, status)
      fake_check(name, status).tap { |klass| klass.verify_only! }
    end

    before do
      touch(root, ".gitignore", "/tmp/\n")
      git(root, "add", "-A")
      git(root, "commit", "-q", "-m", "ignore tmp")
      git(root, "checkout", "-q", "-b", "feature")
      touch(root, "app/models/post.rb", "class Post\nend\n")
    end

    def evidence = JSON.parse(File.read(File.join(root, RailsAgentHarness::Evidence::PATH)))

    it "runs the verify-only checks that plain runs and hooks skip, and writes passing evidence" do
      use_checks(fake_check("rubocop", :pass), slow_check("flows", :pass))

      expect(run_cli).to eq(0)
      expect(calls.map(&:first)).to eq(%w[rubocop])
      expect(run_cli("verify")).to eq(0)
      expect(calls.map(&:first)).to eq(%w[rubocop rubocop flows])
      expect(stdout.string).to include("agent-check: PASS (rubocop, flows)", "evidence written to tmp/agent_harness/verification.json", "bin/agent-check stamp")
      expect(evidence).to include("passed" => true, "failed_rounds" => 0, "branch" => "feature", "files" => 1)
      expect(evidence["checks"].map { |check| check["name"] }).to eq(%w[rubocop flows])
    end

    it "counts failed rounds and tells the agent to stop and ask a human after the third" do
      use_checks(slow_check("flows", :fail))

      2.times { expect(run_cli("verify")).to eq(1) }
      expect(stdout.string).to include("failed round 2 of 3")
      expect(stdout.string).not_to include("STOP")
      expect(run_cli("verify")).to eq(1)
      expect(stdout.string).to include("failed round 3 of 3", "STOP: 3 verification rounds in a row failed", "ask how to continue")
    end

    it "writes no evidence when files change while the checks run" do
      path = File.join(root, "app/models/post.rb")
      editing = Class.new(RailsAgentHarness::Checks::Base) do
        check_name "flows"
        define_method(:call) do
          File.write(path, "class Post; def x; end; end\n")
          pass
        end
      end
      use_checks(editing)

      expect(run_cli("verify")).to eq(1)
      expect(stdout.string).to include("files changed while the checks ran; no evidence written")
      expect(File).not_to exist(File.join(root, RailsAgentHarness::Evidence::PATH))
    end

    it "rejects options that only make sense for single checks" do
      expect(run_cli("verify", "--only", "tests")).to eq(1)
      expect(stderr.string).to include("invalid option: --only")
    end

    it "prints a commit trailer only for current, passing evidence" do
      expect(run_cli("stamp")).to eq(1)
      expect(stderr.string).to include("no verification evidence")

      run_cli("verify")
      expect(run_cli("stamp")).to eq(0)
      expect(stdout.string).to match(/\AVerified-by: bin\/agent-check verify \S+ pass=rubocop,tests fingerprint=\h{12}\n\z/)

      touch(root, "app/models/post.rb", "class Post; end\n")
      expect(run_cli("stamp")).to eq(1)
      expect(stderr.string).to include("files changed after the last bin/agent-check verify")
    end

    it "keeps evidence from verify --base usable for stamp" do
      git(root, "branch", "-q", "develop", "main")
      git(root, "add", "-A")
      git(root, "commit", "-q", "-m", "on feature")
      git(root, "checkout", "-q", "develop")
      touch(root, "README.md", "develop moved\n")
      git(root, "add", "-A")
      git(root, "commit", "-q", "-m", "develop")
      git(root, "checkout", "-q", "feature")
      git(root, "merge", "-q", "--no-edit", "develop")

      expect(run_cli("verify", "--base", "develop")).to eq(0)
      expect(run_cli("stamp")).to eq(0), stderr.string
    end
  end

  describe "review-context" do
    it "prints the base branch rules, protected files and the checklist" do
      git(root, "checkout", "-q", "-b", "feature")
      touch(root, "config/routes.rb", "Rails.application.routes.draw { resources :posts }\n")

      expect(run_cli("review-context")).to eq(0)
      expect(stdout.string).to include("## REVIEW.md from main", "## Files that judge this change", "### Routes and controllers (config/routes.rb)")
      expect(run_cli("review-context", "extra")).to eq(1)
    end
  end

  describe "hook pre-shell" do
    def payload(command) = JSON.generate("tool_name" => "Bash", "tool_input" => {"command" => command})

    it "blocks a push without verification evidence and lets other commands through" do
      expect(run_cli("hook", "pre-shell", stdin: payload("git push -u origin HEAD"))).to eq(2)
      expect(stderr.string).to include("Not publishing yet: no verification evidence", "bin/agent-check verify")

      expect(run_cli("hook", "pre-shell", stdin: payload("bundle exec rspec"))).to eq(0)
    end

    it "blocks the call (exit 2) with the reason when it cannot read the command or check it" do
      expect(run_cli("hook", "pre-shell", stdin: JSON.generate("tool_name" => "Bash", "tool_input" => {}))).to eq(2)
      expect(stderr.string).to include("blocked because the pre-shell guard could not run (no tool_input.command in hook input)")

      expect(run_cli("hook", "pre-shell", stdin: "nope")).to eq(2)
      expect(stderr.string).to include("invalid hook input JSON")

      allow(RailsAgentHarness::PullRequestGate).to receive(:new).and_raise(Errno::ENOENT, "git")
      expect(run_cli("hook", "pre-shell", stdin: payload("git push"))).to eq(2)
      expect(stderr.string).to include("blocked because the pre-shell guard could not run (Errno::ENOENT")
    end
  end

  describe "verify-install" do
    it "fails, naming the problem, when config/agent_harness.yml can't be loaded" do
      allow(RailsAgentHarness::Installation).to receive(:verify).and_return([])
      expect(run_cli("verify-install")).to eq(0)
      expect(stdout.string).to include("agent-check: installation verified")

      touch(root, "config/agent_harness.yml", "colour: blue\n")
      stdout.truncate(stdout.rewind)
      expect(run_cli("verify-install")).to eq(1)
      expect(stdout.string).to include('config/agent_harness.yml: unknown config key "colour"')
      expect(stdout.string).not_to include("installation verified")
    end
  end

  it "exits 1 for an unknown hook event" do
    expect(run_cli("hook", "nope", stdin: "{}")).to eq(1)
    expect(stderr.string).to include("unknown hook \"nope\"")
  end

  it "doesn't load Rails" do
    lib = File.expand_path("../../lib", __dir__)
    output, status = Open3.capture2e("ruby", "-I", lib, "-e", 'require "rails_agent_harness/cli"; print defined?(Rails) ? "rails" : "no rails"')

    expect(status).to be_success, output
    expect(output).to eq("no rails")
  end
end
