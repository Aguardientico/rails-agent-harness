# frozen_string_literal: true

require "yaml"
require "generators/agent_harness/install/install_generator"

RSpec.describe AgentHarness::Generators::InstallGenerator, "rails-verify skill" do
  around do |example|
    Dir.mktmpdir("agent_harness_verify") do |dir|
      @root = dir
      example.run
    end
  end

  attr_reader :root

  def install(args = [])
    described_class.start(args, destination_root: root, shell: Thor::Shell::Basic.new)
  end

  def skill = File.read(File.join(root, ".claude/skills/rails-verify/SKILL.md"))

  def agents = File.read(File.join(root, "AGENTS.md"))

  def rules(text)
    text.lines.drop_while { |line| !line.start_with?("- **Verify before you say done.**") }.take_while { |line| line.start_with?("- **") }.join
  end

  it "writes a skill with valid frontmatter and every verification step, under 200 lines" do
    install
    frontmatter = YAML.safe_load(skill[/\A---\n(.*?)\n---\n/m, 1])

    expect(frontmatter.keys).to eq(%w[name description])
    expect(frontmatter["name"]).to eq("rails-verify")
    expect(frontmatter["description"].length).to be_between(1, 1023)
    expect(skill).to include("bin/agent-check review-context", "config/agent_harness_features.yml", "bin/rails g agent_harness:flow",
      "driven_by :rack_test", "never `sleep`", "PROPERTY_SEED", "Round trips", "Idempotency", "Differential tests",
      "git worktree add ../app-base main", "bin/agent-check verify", "bin/agent-check stamp")
    expect(skill.lines.size).to be < 200
  end

  it "shares the same process rules between the skill and every instruction file" do
    install

    expect(rules(skill)).to include("Stop after three failed rounds", "Flaky tests", "Don't change the judge", "Turn repeated misses into rules")
    expect(rules(agents)).to eq(rules(skill))
    expect(File.read(File.join(root, "GEMINI.md"))).to include(rules(skill))
    expect(File.read(File.join(root, ".github/copilot-instructions.md"))).to include("## Verify end to end", rules(skill))
    expect(agents.index("## Rails code review")).to be < agents.index("## Verify end to end")
  end

  it "uses the app's test framework in examples" do
    touch(root, "test/test_helper.rb")
    install

    expect(skill).to include('test "the total equals the sum of the lines" do', "integration tests (`test/integration/`)")
    expect(skill).not_to include("expect(order.total_cents)")
  end

  it "doesn't promise the publishing gate when no hooks are installed" do
    install(%w[--skip-claude-hooks --skip-client-hooks])

    expect(agents).not_to include("Installed hooks block `git push`")
  end
end
