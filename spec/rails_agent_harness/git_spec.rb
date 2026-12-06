# frozen_string_literal: true

require "rails_agent_harness/git"

RSpec.describe RailsAgentHarness::Git do
  it "returns stdout without what git prints on stderr" do
    with_git_repo do |root|
      File.write(File.join(root, ".git/refs/heads/junk"), "garbage\n")

      expect(described_class.run(root, "for-each-ref", "--format=%(refname)", "refs/heads")).to eq("refs/heads/main\n")
      expect { described_class.run(root, "for-each-ref", "--format=%(refname)", "refs/heads", complete: true) }
        .to raise_error(RailsAgentHarness::Error, /git for-each-ref .* gave an incomplete answer: warning: ignoring broken ref refs\/heads\/junk/)
    end
  end

  it "keeps a silent no apart from a failure" do
    with_git_repo do |root|
      expect(described_class.ask(root, "rev-parse", "--verify", "--quiet", "main")).to match(/\A\h{40}\z/)
      expect(described_class.ask(root, "rev-parse", "--verify", "--quiet", "nope")).to be_nil
      expect { described_class.ask(root, "rev-parse", "--verify", "nope") }.to raise_error(RailsAgentHarness::Error, /failed with exit status 128: fatal: Needed a single revision/)
      expect { described_class.ask(root, "no-such-command") }.to raise_error(RailsAgentHarness::Error, /git no-such-command failed with exit status 1: git: 'no-such-command' is not a git command/)
      expect { described_class.run(root, "rev-parse", "--verify", "--quiet", "nope") }.to raise_error(RailsAgentHarness::Error, "git rev-parse --verify --quiet nope failed with exit status 1")
    end
  end

  it "resolves commits, names that look like options included" do
    with_git_repo do |root|
      head = git(root, "rev-parse", "HEAD").strip

      expect(described_class.commit(root, "main")).to eq(head)
      expect(described_class.commit(root, "HEAD")).to eq(head)
      expect(described_class.commit(root, "refs/heads/main")).to eq(head)
      expect(described_class.commit(root, "nope")).to be_nil
      expect(described_class.commit(root, "--all")).to be_nil
      expect(described_class.commit(root, head)).to eq(head)
      expect(described_class.commit(root, "2" * 40)).to be_nil, "an object id git doesn't have is missing, not broken"
    end
  end

  it "keeps a directory outside any repository apart from a repository git can't read" do
    Dir.mktmpdir do |dir|
      root = File.realpath(dir)
      app = File.join(root, "outer/app")
      FileUtils.mkdir_p(app)
      expect { described_class.repository!(app) }.to raise_error(described_class::NotARepository)

      File.symlink("gone", File.join(root, "outer/.git"))
      expect { described_class.repository!(app) }.to raise_error(RailsAgentHarness::Error) { |error| expect(error).not_to be_a(described_class::NotARepository) }
      FileUtils.rm(File.join(root, "outer/.git"))
      FileUtils.mkdir_p(File.join(root, "outer/.git"))
      expect { described_class.repository!(app) }.to raise_error(RailsAgentHarness::Error) { |error| expect(error).not_to be_a(described_class::NotARepository) }

      original = ENV["GIT_CEILING_DIRECTORIES"]
      ENV["GIT_CEILING_DIRECTORIES"] = File.join(root, "outer")
      expect { described_class.repository!(app) }.to raise_error(described_class::NotARepository), "git doesn't look above a ceiling directory either"
    ensure
      ENV["GIT_CEILING_DIRECTORIES"] = original
    end
  end

  it "caps the output it quotes from a failing command" do
    Dir.mktmpdir do |root|
      expect { described_class.run(root, "diff", "HEAD", "--name-only") }.to raise_error(RailsAgentHarness::Error) do |error|
        expect(error.message.lines.size).to be <= 5
      end
    end
  end
end
