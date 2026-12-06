# frozen_string_literal: true

require "rails_agent_harness/cli"

RSpec.describe RailsAgentHarness::Evidence do
  def changes(root) = RailsAgentHarness::ChangedFiles.new(root, base_branch: "main")

  def fingerprint(root) = described_class.fingerprint(root, changes(root))

  it "fingerprints file contents and deletions, not whether they are committed" do
    with_git_repo("app/a.rb" => "a\n", "app/b.rb" => "b\n") do |root|
      git(root, "checkout", "-q", "-b", "feature")
      empty = fingerprint(root)
      touch(root, "app/a.rb", "changed\n")
      edited = fingerprint(root)
      expect(edited).not_to eq(empty)

      git(root, "add", "-A")
      expect(fingerprint(root)).to eq(edited)
      git(root, "commit", "-q", "-m", "edit")
      expect(fingerprint(root)).to eq(edited)

      FileUtils.rm(File.join(root, "app/b.rb"))
      expect(fingerprint(root)).not_to eq(edited)
    end
  end

  it "ties the fingerprint to the commit when the base branch doesn't resolve" do
    with_git_repo do |root|
      unresolved = -> { described_class.fingerprint(root, RailsAgentHarness::ChangedFiles.new(root, base_branch: "nope")) }
      first = unresolved.call
      touch(root, "app/a.rb", "a\n")
      git(root, "add", "-A")
      git(root, "commit", "-q", "-m", "unverified")

      expect(unresolved.call).not_to eq(first)
    end
  end

  it "changes the fingerprint when a file becomes executable or a symlink" do
    with_git_repo do |root|
      git(root, "checkout", "-q", "-b", "feature")
      touch(root, "bin/task", "echo\n")
      plain = fingerprint(root)
      FileUtils.chmod(0o755, File.join(root, "bin/task"))
      executable = fingerprint(root)
      FileUtils.rm(File.join(root, "bin/task"))
      File.symlink("../README.md", File.join(root, "bin/task"))

      expect([plain, executable, fingerprint(root)].uniq.size).to eq(3)
    end
  end

  it "fingerprints type changes and dangling symlinks" do
    with_git_repo("app/a.rb" => "a\n") do |root|
      git(root, "checkout", "-q", "-b", "feature")
      before = fingerprint(root)
      FileUtils.rm(File.join(root, "app/a.rb"))
      File.symlink("missing.rb", File.join(root, "app/a.rb"))
      typechanged = fingerprint(root)
      File.symlink("nowhere.rb", File.join(root, "app/dangling.rb"))

      expect([before, typechanged, fingerprint(root)].uniq.size).to eq(3)
    end
  end

  it "rejects evidence whose base branch no longer resolves, and raises when git can't tell" do
    with_git_repo do |root|
      git(root, "checkout", "-q", "-b", "feature")
      passed = RailsAgentHarness::Runner::Report.new(results: [], files: [], duration: 0)
      evidence = described_class.new(root)
      evidence.write(report: passed, fingerprint: fingerprint(root), changes: changes(root), base_branch: "main")
      expect(evidence.status("main").ok).to be(true)

      sha = File.read(File.join(root, ".git/refs/heads/main"))
      File.write(File.join(root, ".git/refs/heads/main"), "#{"1" * 40}\n")
      expect { evidence.status("main") }.to raise_error(RailsAgentHarness::Error, /main exists but is not a commit git can read/)

      File.write(File.join(root, ".git/refs/heads/main"), sha)
      git(root, "branch", "-q", "-D", "main")
      expect(evidence.status("main")).to have_attributes(ok: false, message: a_string_starting_with("main no longer resolves (neither main nor origin/main exists)"))
    end
  end

  it "raises instead of resetting the failed rounds when git can't list the branches" do
    with_git_repo do |root|
      failed = RailsAgentHarness::Runner::Report.new(results: [RailsAgentHarness::CheckResult.new(name: "tests", status: :fail)], files: [], duration: 0)
      evidence = described_class.new(root)
      write = -> { evidence.write(report: failed, fingerprint: "f", changes: changes(root), base_branch: "main") }
      expect(write.call["failed_rounds"]).to eq(1)

      status = instance_double(Process::Status, success?: false, exitstatus: 128, signaled?: false)
      allow(RailsAgentHarness::Processes).to receive(:capture).and_call_original
      allow(RailsAgentHarness::Processes).to receive(:capture).with("git", *RailsAgentHarness::Git::OPTIONS, "for-each-ref", any_args).and_return(["", "fatal: bad ref\n", status])

      expect { write.call }.to raise_error(RailsAgentHarness::Error, /git for-each-ref .* failed with exit status 128: fatal: bad ref/)
      expect(described_class.load(root)["failed_rounds"]).to eq(1)

      allow(RailsAgentHarness::Processes).to receive(:capture).and_call_original
      File.write(File.join(root, ".git/refs/heads/other"), "garbage\n")
      expect { write.call }.to raise_error(RailsAgentHarness::Error, /gave an incomplete answer: warning: ignoring broken ref refs\/heads\/other/)
      expect(described_class.load(root)["failed_rounds"]).to eq(1)
    end
  end

  it "records a detached HEAD by its commit" do
    with_git_repo do |root|
      git(root, "checkout", "-q", "--detach")
      passed = RailsAgentHarness::Runner::Report.new(results: [], files: [], duration: 0)
      head = git(root, "rev-parse", "HEAD").strip

      record = described_class.new(root).write(report: passed, fingerprint: "f", changes: changes(root), base_branch: "main")
      expect(record).to include("branch" => head, "head" => head, "on_base" => false)
    end
  end

  it "counts failed rounds on a branch with no commits yet" do
    Dir.mktmpdir do |root|
      git(root, "init", "-q", "-b", "main")
      failed = RailsAgentHarness::Runner::Report.new(results: [RailsAgentHarness::CheckResult.new(name: "tests", status: :fail)], files: [], duration: 0)
      evidence = described_class.new(root)
      write = -> { evidence.write(report: failed, fingerprint: "f", changes: changes(root), base_branch: "main") }

      expect([write.call, write.call].map { |record| record["failed_rounds"] }).to eq([1, 2])
    end
  end

  it "ignores its own evidence file even when tmp/ is not ignored" do
    with_git_repo do |root|
      before = fingerprint(root)
      touch(root, described_class::PATH, "{}")

      expect(fingerprint(root)).to eq(before)
    end
  end

  it "counts consecutive failed rounds on a branch and resets them on a pass" do
    with_git_repo do |root|
      evidence = described_class.new(root)
      failed = RailsAgentHarness::Runner::Report.new(results: [RailsAgentHarness::CheckResult.new(name: "tests", status: :fail)], files: [], duration: 0)
      passed = RailsAgentHarness::Runner::Report.new(results: [RailsAgentHarness::CheckResult.new(name: "tests", status: :pass)], files: [], duration: 0)
      write = ->(report) { evidence.write(report: report, fingerprint: "f", changes: changes(root), base_branch: "main") }

      expect([write.call(failed), write.call(failed), write.call(failed)].map { |record| record["failed_rounds"] }).to eq([1, 2, 3])
      expect(write.call(passed)["failed_rounds"]).to eq(0)
      git(root, "checkout", "-q", "-b", "other")
      write.call(failed)
      git(root, "checkout", "-q", "main")
      expect(write.call(failed)["failed_rounds"]).to eq(1)
      git(root, "checkout", "-q", "other")
      expect(write.call(failed)["failed_rounds"]).to eq(2)
    end
  end

  it "keeps only the running streaks of branches that still exist" do
    with_git_repo do |root|
      evidence = described_class.new(root)
      failed = RailsAgentHarness::Runner::Report.new(results: [RailsAgentHarness::CheckResult.new(name: "tests", status: :fail)], files: [], duration: 0)
      passed = RailsAgentHarness::Runner::Report.new(results: [RailsAgentHarness::CheckResult.new(name: "tests", status: :pass)], files: [], duration: 0)
      write = ->(report) { evidence.write(report: report, fingerprint: "f", changes: changes(root), base_branch: "main")["failed_rounds_by_branch"] }

      %w[one two].each do |branch|
        git(root, "checkout", "-q", "-b", branch, "main")
        write.call(failed)
      end
      expect(write.call(failed)).to eq("one" => 1, "two" => 2)
      expect(write.call(passed)).to eq("one" => 1)
      git(root, "checkout", "-q", "main")
      git(root, "branch", "-q", "-D", "one")
      expect(write.call(passed)).to eq({})
      git(root, "checkout", "-q", "--detach")
      expect(write.call(failed).values).to eq([1])
      git(root, "checkout", "-q", "main")
      expect(write.call(failed)).to eq("main" => 1)
    end
  end

  it "reports missing, failed, stale and current evidence" do
    with_git_repo do |root|
      evidence = described_class.new(root)
      expect(evidence.status("main").message).to include("no verification evidence")

      record = {"passed" => false, "checks" => [{"name" => "flows", "status" => "fail"}], "fingerprint" => fingerprint(root)}
      touch(root, described_class::PATH, JSON.generate(record))
      expect(evidence.status("main").message).to include("failed (flows)")

      touch(root, described_class::PATH, JSON.generate(record.merge("passed" => true, "fingerprint" => "old")))
      expect(evidence.status("main").message).to include("files changed")

      touch(root, described_class::PATH, JSON.generate(record.merge("passed" => true)))
      expect(evidence.status("main").ok).to be(true)

      touch(root, described_class::PATH, "not json")
      expect(evidence.status("main").ok).to be(false)
    end
  end

  it "builds a one-line commit trailer" do
    record = {"harness" => "0.1.0", "fingerprint" => "a" * 64,
              "checks" => [{"name" => "rubocop", "status" => "pass"}, {"name" => "flows", "status" => "skip"}, {"name" => "tests", "status" => "pass"}]}

    expect(described_class.new("/tmp").trailer(record)).to eq("Verified-by: bin/agent-check verify 0.1.0 pass=rubocop,tests skip=flows fingerprint=aaaaaaaaaaaa")
  end
end
