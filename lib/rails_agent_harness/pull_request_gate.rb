# frozen_string_literal: true

require "open3"
require "rails_agent_harness"
require "rails_agent_harness/changed_files"
require "rails_agent_harness/configuration"
require "rails_agent_harness/evidence"

module RailsAgentHarness
  # Stops an agent from publishing a change (`git push`, `gh pr create`) that
  # `bin/agent-check verify` has not passed on. It never runs the checks itself, so it stays
  # fast enough for pre-tool hooks: it compares the current change with the evidence file.
  class PullRequestGate
    SEPARATORS = /&&|\|\||[;|&\n]/
    QUOTED = /"(?:\\.|[^"\\])*"|'[^']*'/
    GROUPING = /\A(?:\$\(|[({`])+/
    PREFIXES = %w[env command exec nohup time sudo if then else elif do while until ! xargs].freeze
    GIT_OPTIONS_WITH_VALUE = %w[-C -c --git-dir --work-tree --namespace --exec-path --config-env].freeze

    # Whether a shell command line pushes commits or opens a pull request.
    def self.publishes?(command)
      unquoted = command.to_s.gsub(QUOTED) { |quoted| quoted[1..-2].match?(/[\s;&|]/) ? "''" : quoted[1..-2] }
      unquoted.split(SEPARATORS).any? do |segment|
        words = segment.split.map { |word| word.sub(GROUPING, "").sub(/[)}`]+\z/, "") }.reject(&:empty?)
        words = words.drop_while { |word| PREFIXES.include?(word) || word.match?(/\A[A-Za-z_][A-Za-z0-9_]*=/) }
        git_push?(words) || gh_pr_create?(words)
      end
    end

    def self.git_push?(words)
      return false unless words.first && File.basename(words.first) == "git"

      index = 1
      while words[index]&.start_with?("-")
        index += GIT_OPTIONS_WITH_VALUE.include?(words[index]) ? 2 : 1
      end
      words[index] == "push"
    end
    private_class_method :git_push?

    def self.gh_pr_create?(words)
      return false unless words.first && File.basename(words.first) == "gh"

      index = words.index("pr")
      !index.nil? && words[index + 1] == "create"
    end
    private_class_method :gh_pr_create?

    def initialize(root:)
      @root = root.to_s
    end

    # nil when `command` may run; otherwise the reason it may not.
    def check(command)
      return unless self.class.publishes?(command)

      config = Configuration.load(@root)
      return unless config.guard_enabled?(:pull_request)

      dirty = uncommitted
      unless dirty.empty?
        shown = dirty.first(5).join(", ") + ((dirty.size > 5) ? ", ..." : "")
        return blocked("commit or stash your changes first, so the pushed commits are what bin/agent-check verify checked (uncommitted: #{shown})")
      end

      status = Evidence.new(@root).status(config.base_branch)
      blocked(status.message) unless status.ok
    rescue Error
      nil
    end

    private

    def blocked(reason)
      "Not publishing yet: #{reason}. Run bin/agent-check verify, fix what it reports, commit, then push or open the pull request. " \
        "Disable with guards.pull_request.enabled: false in config/agent_harness.yml."
    end

    # Tracked files with staged or unstaged changes and untracked files, root-relative.
    def uncommitted
      paths = [%w[diff HEAD --name-only --relative -z], %w[ls-files --others --exclude-standard -z]].flat_map do |args|
        output, status = Open3.capture2e("git", "-c", "core.quotepath=false", *args, chdir: @root)
        status.success? ? RailsAgentHarness.utf8(output).split("\0") : []
      end
      paths.uniq.reject { |path| path.empty? || Evidence.own?(path) }
    end
  end
end
