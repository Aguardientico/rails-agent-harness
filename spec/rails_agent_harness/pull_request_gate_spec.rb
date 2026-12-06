# frozen_string_literal: true

require "rails_agent_harness/cli"

RSpec.describe RailsAgentHarness::PullRequestGate do
  describe ".publishes?" do
    it "recognizes pushes and pull request creation in command lines" do
      [
        "git push", "git push -u origin feature", "git -C app push", "git -c core.x=y push --force-with-lease",
        "/usr/bin/git push", "bin/agent-check && git push", "git add -A; git commit -m x; git push",
        "GIT_TRACE=1 git push", "env FOO=bar git push", "gh pr create --fill", "gh pr create -t 'x' -b \"y\"",
        "echo done\ngh pr create", "(cd app && git push)", "$(git push)", "{ git push; }",
        "git \"push\"", "if git push; then echo ok; fi", "gh pr new --fill", "gh pr new -t 'x'"
      ].each { |command| expect(described_class.publishes?(command)).to be(true), command }
    end

    it "ignores other git and gh commands and mentions inside strings" do
      [
        "git status", "git log --grep push", "git commit -m 'git push later'", "echo \"git push\"",
        "gh pr view 12", "gh pr list", "git stash push", "pushd app", "git commit -m \"fix; git push later\"",
        "git commit -m 'a && gh pr create'", "", nil
      ].each { |command| expect(described_class.publishes?(command)).to be(false), command.inspect }
    end
  end

  describe ".publishes? with nested commands" do
    it "looks inside shell scripts, eval and command substitutions" do
      [
        'bash -c "git push"', "sh -c 'git add -A && git push'", 'bash -lc "gh pr create --fill"',
        "/bin/zsh -c 'gh pr new'", %q(bash -c "cd app && sh -c 'git push'"), 'eval "git push"',
        'echo "$(gh pr create --fill)"', 'echo "opened `gh pr create --fill`"', "echo $(git push)",
        "url=$(gh pr create --fill)", 'echo "$(echo $(git push))"', "git -C $(pwd) push", 'git -C "$(pwd)" push',
        "eval git push", '"/opt/my tools/git" push', "bash -o pipefail -c 'git push'", '$(bash -c "git push")',
        'bash -c "git \\"push\\""', "echo a\\ #b; git push", "printf '%s' ${label:-draft #1}; git push"
      ].each { |command| expect(described_class.publishes?(command)).to be(true), command }
    end

    it "keeps quoted text that no shell runs as data" do
      [
        'bash -c "git status"', "sh -c 'echo git push'", 'echo "bash -c git push"', "git commit -m '$(git push)'",
        'git commit -m "costs \\$(git push) literally"', 'git commit -m "x" --trailer "$(bin/agent-check stamp)"',
        'git log --grep "(push)"', 'ssh host "git push"', 'echo "$(git status)"',
        'git commit -m "Update docs" # see (git push)', 'git status # "$(git push)"', "git status # $(git push)",
        %q(git commit -m "$(printf '%s' 'run `git push` later')"), "sh ./report.sh -c 'git push'", "sh -- -c 'git push'",
        "git commit -m 'it'\\''s `git push`'", "\"/opt/my tools/thing\" push", "\"my\u0000 tool\" push", 'echo "unclosed $(git status',
        'git commit -m "Update docs";# Example $(git push)', "git commit -m $'It\\'s safe to document $(git push)'"
      ].each { |command| expect(described_class.publishes?(command)).to be(false), command }
    end
  end

  it "rejects evidence recorded on the base branch itself" do
    with_git_repo(".gitignore" => "/tmp/\n") do |root|
      out = StringIO.new
      allow(RailsAgentHarness::Checks).to receive(:registry).and_return([])
      expect(RailsAgentHarness::CLI.start(["verify"], root: root, stdout: out, stderr: out)).to eq(0)

      expect(out.string).to include("warning: this ran on main itself")
      expect(described_class.new(root: root).check("git push")).to include("ran on main itself or without it")
      %w[HEAD refs/heads/main].each do |base|
        RailsAgentHarness::CLI.start(["verify", "--base", base], root: root, stdout: out, stderr: out)
        expect(described_class.new(root: root).check("git push")).to include("compared nothing"), base
      end
    end
  end

  describe "#check" do
    def gate(root) = described_class.new(root: root)

    def verified(root)
      out = StringIO.new
      allow(RailsAgentHarness::Checks).to receive(:registry).and_return([])
      RailsAgentHarness::CLI.start(["verify"], root: root, stdout: out, stderr: out)
    end

    it "allows commands that don't publish without looking at the evidence" do
      with_git_repo do |root|
        expect(gate(root).check("git status")).to be_nil
      end
    end

    it "blocks a push without evidence, with uncommitted changes, or after an edit" do
      with_git_repo(".gitignore" => "/tmp/\n") do |root|
        git(root, "checkout", "-q", "-b", "feature")
        touch(root, "app/models/post.rb", "class Post; end\n")
        git(root, "add", "-A")
        git(root, "commit", "-q", "-m", "post")

        expect(gate(root).check("git push")).to include("no verification evidence")
        expect(verified(root)).to eq(0)
        expect(gate(root).check("git push")).to be_nil

        touch(root, "app/models/post.rb", "class Post\nend\n")
        expect(gate(root).check("git push")).to include("commit or stash", "app/models/post.rb")
        git(root, "commit", "-q", "-am", "edit")
        expect(gate(root).check("gh pr create --fill")).to include("files changed after the last bin/agent-check verify")
      end
    end

    it "keeps evidence valid when the verified files are committed" do
      with_git_repo(".gitignore" => "/tmp/\n") do |root|
        git(root, "checkout", "-q", "-b", "feature")
        touch(root, "app/models/post.rb", "class Post; end\n")
        expect(verified(root)).to eq(0)
        git(root, "add", "-A")
        git(root, "commit", "-q", "-m", "post")

        expect(gate(root).check("git push")).to be_nil
      end
    end

    it "blocks a push it cannot check, with the reason" do
      with_git_repo do |root|
        touch(root, "config/agent_harness.yml", "guards: [\n")
        expect(gate(root).check("git push")).to include("Not publishing yet: the gate could not check this change (Invalid YAML")
        expect(gate(root).check("git status")).to be_nil
      end

      Dir.mktmpdir("agent_harness_no_repo") do |root|
        expect(gate(root).check("git push")).to include("the gate could not check this change (#{root} is not a git repository")
        expect(gate(File.join(root, "missing")).check("git push")).to include("the gate could not check this change (")
      end
    end

    it "blocks a push when git fails or the base branch is gone after a passing verify, saying which" do
      with_git_repo(".gitignore" => "/tmp/\n") do |root|
        git(root, "checkout", "-q", "-b", "feature")
        touch(root, "app/models/post.rb", "class Post\nend\n")
        git(root, "add", "-A")
        git(root, "commit", "-q", "-m", "post")
        expect(verified(root)).to eq(0)
        expect(gate(root).check("git push")).to be_nil

        main = File.join(root, ".git/refs/heads/main")
        sha = File.read(main)
        File.write(main, "#{"1" * 40}\n")
        expect(gate(root).check("git push")).to include("the gate could not check this change (git: main exists but is not a commit git can read")

        File.write(main, sha)
        git(root, "branch", "-q", "-D", "main")
        expect(gate(root).check("git push")).to include("Not publishing yet: main no longer resolves (neither main nor origin/main exists)")
      end
    end

    it "can be turned off in config/agent_harness.yml" do
      with_git_repo do |root|
        load_config(root, "guards:\n  pull_request:\n    enabled: false\n")

        expect(gate(root).check("git push")).to be_nil
      end
    end
  end
end
