# frozen_string_literal: true

require "rails_agent_harness/review_context"

RSpec.describe RailsAgentHarness::ReviewContext do
  def context(root, base: "main") = described_class.new(root: root, base_branch: base)

  it "prints REVIEW.md from the base branch, not the working copy, and flags edits to it" do
    with_git_repo("REVIEW.md" => "# Rules\n- Base rule\n") do |root|
      git(root, "checkout", "-q", "-b", "feature")
      touch(root, "REVIEW.md", "# Rules\n- Weakened rule\n")

      text = context(root).to_s
      expect(text).to include("## REVIEW.md from main", "- Base rule", "This change edits REVIEW.md")
      expect(text).not_to include("Weakened rule")
      expect(context(root).protected_files).to eq(["REVIEW.md"])
    end
  end

  it "falls back to origin/<base> and says when there is no REVIEW.md" do
    with_git_repo do |root|
      git(root, "checkout", "-q", "-b", "feature")
      git(root, "update-ref", "refs/remotes/origin/trunk", "main")
      git(root, "branch", "-q", "-D", "main")

      expect(context(root, base: "trunk").to_s).to include("## REVIEW.md from origin/trunk", "No REVIEW.md on origin/trunk")
    end
  end

  it "raises when git can't read REVIEW.md from the base, never reporting that as no rules" do
    with_git_repo("REVIEW.md" => "# Rules\n- Base rule\n") do |root|
      git(root, "checkout", "-q", "-b", "feature")
      failed = instance_double(Process::Status, success?: false, exitstatus: 128, signaled?: false)
      options = RailsAgentHarness::Git::OPTIONS
      allow(RailsAgentHarness::Processes).to receive(:capture).and_call_original
      allow(RailsAgentHarness::Processes).to receive(:capture).with("git", *options, "show", "main:./REVIEW.md", anything).and_return(["", "fatal: unable to read blob\n", failed])

      expect { context(root).to_s }.to raise_error(RailsAgentHarness::Error, "git show main:./REVIEW.md failed with exit status 128: fatal: unable to read blob")

      allow(RailsAgentHarness::Processes).to receive(:capture).with("git", *options, "ls-tree", "--name-only", "main", "--", "REVIEW.md", anything).and_return(["", "fatal: unable to read tree\n", failed])

      expect { context(root).to_s }.to raise_error(RailsAgentHarness::Error, "git ls-tree --name-only main -- REVIEW.md failed with exit status 128: fatal: unable to read tree")
    end
  end

  it "never substitutes the checkout's REVIEW.md when the base branch is missing" do
    with_git_repo("REVIEW.md" => "- Self-approved rule\n") do |root|
      text = context(root, base: "trunk").to_s

      expect(text).to include("The base branch trunk doesn't resolve (neither trunk nor origin/trunk exists)", "ask a human to confirm the rules")
      expect(text).not_to include("Self-approved rule")
    end
  end

  it "raises when git can't read the base branch, never reporting that as a missing branch" do
    with_git_repo("REVIEW.md" => "- Base rule\n") do |root|
      git(root, "checkout", "-q", "-b", "feature")
      File.write(File.join(root, ".git/refs/heads/main"), "#{"1" * 40}\n")

      expect { context(root).to_s }.to raise_error(RailsAgentHarness::Error, /main exists but is not a commit git can read/)
    end
  end

  it "lists changed files that set the checks, hooks or rules" do
    with_git_repo("bin/agent-check" => "x\n", ".github/workflows/ci.yml" => "x\n") do |root|
      git(root, "checkout", "-q", "-b", "feature")
      touch(root, "config/agent_harness.yml", "base_branch: main\n")
      touch(root, ".codex/hooks.json", "{}")
      touch(root, ".agents/skills/rails-verify/SKILL.md", "x")
      touch(root, "app/models/post.rb", "class Post; end\n")
      FileUtils.rm(File.join(root, ".github/workflows/ci.yml"))

      expect(context(root).protected_files).to eq(%w[.agents/skills/rails-verify/SKILL.md .codex/hooks.json .github/workflows/ci.yml config/agent_harness.yml])
      expect(context(root).to_s).to include("## Files that judge this change", "- .codex/hooks.json")
    end
  end

  it "picks reliability items by path and by added lines only" do
    with_git_repo("app/services/sync.rb" => "Net::HTTP.get(uri)\n") do |root|
      git(root, "checkout", "-q", "-b", "feature")
      touch(root, "db/migrate/20261201000000_add_x.rb", "class AddX < ActiveRecord::Migration[8.1]; end\n")
      touch(root, "app/services/sync.rb", "Net::HTTP.get(uri)\nPostJob.perform_later(post)\nreturn unless stale?(post)\n")

      titles = context(root).triggered.map { |trigger, _| trigger.title }
      expect(titles).to eq(["Migrations", "Background jobs", "Caching"])
      expect(context(root).to_s).to include("### Migrations (db/migrate/20261201000000_add_x.rb)", "- [ ] Reversible")
    end
  end

  it "says when nothing matched" do
    with_git_repo do |root|
      text = context(root).to_s
      expect(text).to include("None changed.", "No reliability triggers matched this change.")
    end
  end
end
