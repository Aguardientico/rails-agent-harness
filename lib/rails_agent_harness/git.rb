# frozen_string_literal: true

require "rails_agent_harness"
require "rails_agent_harness/processes"

module RailsAgentHarness
  # Runs git in a directory and keeps apart the three ways a command can end: it worked, it
  # answered "no" (exit status 1 and nothing printed: a name that doesn't exist, no merge
  # base), or it broke. Only the first two are answers; the third is always an error.
  module Git
    # There is no repository at all, as opposed to one that git can't read.
    class NotARepository < Error; end

    OPTIONS = ["-c", "core.quotepath=false"].freeze
    OBJECT_ID = /\A(?:\h{40}|\h{64})\z/

    # Raises NotARepository when `root` is in no git repository, and Error when it is in one
    # that git can't use.
    def self.repository!(root)
      run(root, "rev-parse", "--is-inside-work-tree")
    rescue Error => e
      raise if e.is_a?(NotARepository) || ENV.key?("GIT_DIR") || inside_repository?(root)

      raise NotARepository, "#{root} is not a git repository; bin/agent-check needs git to find changed files"
    end

    # stdout of a git command that must succeed. What it prints on stderr is only for the
    # error; with `complete: true` a warning there is an error too, for commands whose output
    # is trusted to be a whole list (git lists refs "ignoring" the ones it can't read).
    def self.run(root, *args, complete: false)
      stdout, stderr, status = capture(root, args)
      return RailsAgentHarness.utf8(stdout) if status.success? && !(complete && !stderr.strip.empty?)

      raise Error, failure(args, status, stderr + stdout)
    end

    # The stripped stdout of a git command that answers a question, or nil when the answer is
    # "no": exit status 1 with nothing printed. Anything else is an error.
    def self.ask(root, *args)
      stdout, stderr, status = capture(root, args)
      return RailsAgentHarness.utf8(stdout).strip if status.success?
      return nil if status.exitstatus == 1 && (stdout + stderr).strip.empty?

      raise Error, failure(args, status, stderr + stdout)
    end

    # The commit `revision` names, or nil when nothing has that name. A name that exists and
    # isn't a readable commit (a ref to a missing object, a tree) is an error, not a missing name.
    def self.commit(root, revision)
      sha = ask(root, "rev-parse", "--verify", "--quiet", "--end-of-options", "#{revision}^{commit}")
      return sha if sha
      # git takes any full object id for a name that exists, whether or not it has the object.
      return nil if revision.match?(OBJECT_ID) && !ask(root, "cat-file", "-e", revision)
      return nil unless ask(root, "rev-parse", "--verify", "--quiet", "--end-of-options", revision)

      raise Error, "git: #{revision} exists but is not a commit git can read (git fsck shows what is broken)"
    end

    def self.capture(root, args)
      Processes.capture("git", *OPTIONS, *args, chdir: root.to_s)
    rescue SystemCallError => e
      raise Error, "git #{args.join(" ")} could not run: #{e.message}"
    end
    private_class_method :capture

    def self.failure(args, status, output)
      ended = if status.signaled?
        "was killed by signal #{status.termsig}"
      elsif status.success?
        "gave an incomplete answer"
      else
        "failed with exit status #{status.exitstatus}"
      end
      detail = RailsAgentHarness.utf8(output).strip.lines.first(5).join.strip
      "git #{args.join(" ")} #{ended}#{": #{detail}" unless detail.empty?}"
    end
    private_class_method :failure

    def self.inside_repository?(root)
      directory = File.expand_path(root.to_s)
      ceilings = ENV["GIT_CEILING_DIRECTORIES"].to_s.split(File::PATH_SEPARATOR).map { |path| File.expand_path(path) }
      loop do
        return true if File.exist?(File.join(directory, ".git")) || File.symlink?(File.join(directory, ".git"))

        parent = File.dirname(directory)
        return false if parent == directory || ceilings.include?(parent)

        directory = parent
      end
    end
    private_class_method :inside_repository?
  end
end
