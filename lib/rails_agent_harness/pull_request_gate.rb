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
    PLACEHOLDER = /\u{E000}(\d+)\u{E000}/
    SUBSTITUTION = "\u{E001}"
    COMMENT = /(?<=\A|[\s;&|()])#[^\n]*/
    ANSI_QUOTED = /\$'(?:\\.|[^'\\])*'/
    PARAMETER = /\$\{[^}]*\}/
    GROUPING = /\A(?:[({])+/
    PREFIXES = %w[env command exec nohup time sudo if then else elif do while until ! xargs].freeze
    GIT_OPTIONS_WITH_VALUE = %w[-C -c --git-dir --work-tree --namespace --exec-path --config-env].freeze
    SHELLS = %w[sh bash zsh dash ksh].freeze
    SHELL_OPTIONS_WITH_VALUE = %w[-o +o -O +O --rcfile --init-file].freeze
    GH_PR_CREATE = %w[create new].freeze
    MAX_DEPTH = 5

    # Whether a shell command line pushes commits or opens a pull request. Quoted text and
    # comments are data, except where the shell runs them: command substitutions (also inside
    # double quotes) and the script given to `sh -c` (bash, zsh, ...) or `eval`.
    def self.publishes?(command, depth = 0)
      return false if depth > MAX_DEPTH

      quoted = []
      escape_end = nil
      text = command.to_s.delete("\u0000\u{E000}\u{E001}").gsub(/\\.|#{ANSI_QUOTED}|#{PARAMETER}|#{QUOTED}|#{COMMENT}/mo) do |literal|
        start = $~.begin(0)
        next literal.tap { escape_end = $~.end(0) } if literal.start_with?("\\")
        next (start == escape_end) ? literal : "" if literal.start_with?("#")
        next literal if literal.start_with?("${")

        literal = "'#{literal[2..-2].delete("'")}'" if literal.start_with?("$'")
        next literal[1..-2] unless literal[1..-2].match?(/[\s;&|()`#]/)

        quoted << literal
        "\u{E000}#{quoted.size - 1}\u{E000}"
      end
      restore = ->(part) { part.gsub(PLACEHOLDER) { quoted.fetch($1.to_i) } }
      text, nested = substitutions(text)
      nested = nested.map(&restore) + quoted.select { |literal| literal.start_with?('"') }.flat_map { |literal| substitutions(literal[1..-2]).last }
      return true if nested.any? { |script| publishes?(script, depth + 1) }

      text.split(SEPARATORS).any? do |segment|
        words = segment.split.map { |word| word.sub(GROUPING, "").sub(/[)}]+\z/, "") }.reject(&:empty?)
        words = words.drop_while { |word| PREFIXES.include?(word) || word.match?(/\A[A-Za-z_][A-Za-z0-9_]*=/) }
        words = words.map { |word| word.match?(/\A#{PLACEHOLDER}\z/o) ? unquote(quoted.fetch(word[PLACEHOLDER, 1].to_i)) : word }
        git_push?(words) || gh_pr_create?(words) || scripts(words).any? { |script| publishes?(script, depth + 1) }
      end
    end

    # What the shell passes on for a quoted word: double quotes drop one level of escapes.
    def self.unquote(literal)
      literal.start_with?('"') ? literal[1..-2].gsub(/\\(["\\$`])/, '\1') : literal[1..-2]
    end
    private_class_method :unquote

    # `text` with each top-level `$(...)` and backtick substitution replaced by a one-word
    # marker, and the contents of those substitutions. Quoted text inside a `$(...)` is skipped
    # when looking for its closing parenthesis, and left for the nested check to judge.
    def self.substitutions(text)
      outer = +""
      found = []
      index = 0
      while index < text.size
        if text[index] == "\\"
          outer << text[index, 2]
          index += 2
        elsif text[index] == "`"
          close = text.index(/(?<!\\)`/, index + 1) || text.size
          found << text[(index + 1)...close]
          outer << SUBSTITUTION
          index = close + 1
        elsif text[index, 2] == "$("
          close = closing_parenthesis(text, index + 2)
          found << text[(index + 2)...close]
          outer << SUBSTITUTION
          index = close + 1
        else
          outer << text[index]
          index += 1
        end
      end
      [outer, found]
    end
    private_class_method :substitutions

    # The index of the `)` that closes a `$(` whose contents start at `index` (the end of the
    # text when it is never closed).
    def self.closing_parenthesis(text, index)
      depth = 1
      while index < text.size
        if text[index] == "\\"
          index += 1
        elsif (literal = text[index..][/\A(?:#{QUOTED})/o])
          index += literal.size - 1
        elsif text[index] == "("
          depth += 1
        elsif text[index] == ")"
          depth -= 1
          return index if depth.zero?
        end
        index += 1
      end
      text.size
    end
    private_class_method :closing_parenthesis

    # The scripts a segment hands to a shell: the arguments of `eval`, and the one after `-c`
    # among the options of `sh` (bash, zsh, ...).
    def self.scripts(words)
      return [] unless words.first
      return [words.drop(1).join(" ")] if words.first == "eval"
      return [] unless SHELLS.include?(File.basename(words.first))

      index = 1
      while words[index]&.match?(/\A[-+]/) && words[index] != "--"
        return [words[index + 1].to_s] if words[index].match?(/\A-[A-Za-z]*c\z/)

        index += SHELL_OPTIONS_WITH_VALUE.include?(words[index]) ? 2 : 1
      end
      []
    end
    private_class_method :scripts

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
      !index.nil? && GH_PR_CREATE.include?(words[index + 1])
    end
    private_class_method :gh_pr_create?

    def initialize(root:)
      @root = root.to_s
    end

    # nil when `command` may run; otherwise the reason it may not. A publishing command the
    # gate cannot check (broken config, failing git) is blocked, never waved through.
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
    rescue Error, SystemCallError => e
      blocked("the gate could not check this change (#{e.message.strip})")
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
        output = RailsAgentHarness.utf8(output)
        raise Error, "git #{args.first} failed: #{output.strip}" unless status.success?

        output.split("\0")
      end
      paths.uniq.reject { |path| path.empty? || Evidence.own?(path) }
    end
  end
end
