# frozen_string_literal: true

require "json"
require "open3"
require "optparse"
require "rails_agent_harness"
require "rails_agent_harness/app_detector"
require "rails_agent_harness/changed_files"
require "rails_agent_harness/guards/migration_guard"
require "rails_agent_harness/paths"
require "rails_agent_harness/runner"
require "rails_agent_harness/client_hook"
require "rails_agent_harness/evidence"
require "rails_agent_harness/installation"
require "rails_agent_harness/pull_request_gate"
require "rails_agent_harness/review_context"

module RailsAgentHarness
  # `bin/agent-check`. Never loads Rails or the host app.
  #
  #   bin/agent-check [options]          check the change set; exit 0 (pass) or 1 (failure)
  #   bin/agent-check verify [options]   every check, including the slow ones, then write the evidence
  #   bin/agent-check stamp              print a commit trailer for passing, current evidence
  #   bin/agent-check review-context     review rules from the base branch and a checklist for the diff
  #   bin/agent-check hook EVENT         Claude Code hook: exit 0 (pass or nothing to check),
  #                                      2 (check failure or blocked call, reason on stderr; also
  #                                      a pre-tool guard that could not run) or 1 (the hook failed)
  class CLI
    # Hook event (as passed on the command line) => method handling it.
    HOOKS = {"pre-tool-use" => :pre_tool_use_hook, "pre-shell" => :pre_shell_hook, "post-tool-use" => :post_tool_use_hook, "stop" => :stop_hook}
    # Hooks that guard a tool call before it runs.
    BLOCKING_HOOKS = %w[pre-tool-use pre-shell].freeze

    # `root` is the app directory; the generated binstub passes its own app so the right app is
    # checked even when it lives in a subdirectory of a larger repository.
    def self.start(argv, stdin: $stdin, stdout: $stdout, stderr: $stderr, env: ENV, root: nil)
      new(stdin: stdin, stdout: stdout, stderr: stderr, env: env, root: root).run(argv.dup)
    end

    def initialize(stdin:, stdout:, stderr:, env:, root: nil)
      @stdin = stdin
      @stdout = stdout
      @stderr = stderr
      @env = env
      @root = File.expand_path(RailsAgentHarness.utf8(root)) if root
    end

    def run(argv)
      return hook(argv[1]) if argv.first == "hook"
      if argv.first == "client-hook"
        return ClientHook.new(root: root, stdout: @stdout, stderr: @stderr).call(argv[1], argv[2], @stdin)
      end
      if argv == ["verify-install"]
        problems = Installation.verify(root)
        begin
          Configuration.load(root)
        rescue ConfigurationError => e
          problems << e.message
        end
        @stdout.puts(problems.empty? ? "agent-check: installation verified" : problems.join("\n"))
        return problems.empty? ? 0 : 1
      end
      return stamp if argv == ["stamp"]
      return review_context(argv.drop(1)) if argv.first == "review-context"
      return verify(argv.drop(1)) if argv.first == "verify"

      check(argv)
    rescue => e
      @stderr.puts "agent-check: #{e.class}: #{e.message}"
      1
    end

    private

    def check(argv)
      options = parse_options(argv)
      return options if options.is_a?(Integer)

      config = Configuration.load(root)
      if options[:files]
        files = options[:files]
        # With --base, "added" (for the migrations check) is worked out against that branch;
        # outside a git repository the check falls back on its own.
        if options[:base]
          added = begin
            changes = ChangedFiles.new(root, base_branch: options[:base])
            warn_unresolved_base(changes, options[:base])
            changes.added
          rescue Error => e
            @stderr.puts "agent-check: warning: --base #{options[:base]}: #{e.message}; working out added files without it"
            nil
          end
        end
      else
        changes = ChangedFiles.new(root, base_branch: options[:base] || config.base_branch)
        warn_unresolved_base(changes, options[:base]) if options[:base]
        files = changes.list
        added = changes.added
      end
      report = runner(config, files, options[:only], added: added, changes: options[:files] ? nil : changes).call
      @stdout.puts report.to_s(max_lines: config.max_output_lines, verbose: options[:verbose])
      report.failed? ? 1 : 0
    end

    # Every check on the change set, the slow ones included, then the evidence file. Evidence
    # is only written when no file changed while the checks ran.
    def verify(argv)
      options = parse_options(argv, verify: true)
      return options if options.is_a?(Integer)

      config = Configuration.load(root)
      base = options[:base] || config.base_branch
      changes = ChangedFiles.new(root, base_branch: base)
      warn_unresolved_base(changes, options[:base]) if options[:base]
      before = Evidence.fingerprint(root, changes)
      report = runner(config, changes.list, Checks.registry.map(&:check_name), added: changes.added, changes: changes).call
      @stdout.puts report.to_s(max_lines: config.max_output_lines, verbose: options[:verbose])
      if Evidence.fingerprint(root, ChangedFiles.new(root, base_branch: base)) != before
        @stdout.puts "agent-check verify: files changed while the checks ran; no evidence written. Run bin/agent-check verify again."
        return 1
      end

      record = Evidence.new(root).write(report: report, fingerprint: before, changes: changes, base_branch: base)
      if !record["base_resolved"] || record["on_base"]
        @stdout.puts "agent-check verify: warning: this ran on #{base} itself or without it, so it checked only uncommitted changes; " \
          "the publishing gate and stamp need a verify on a branch made from #{base}."
      end
      if report.failed?
        @stdout.puts "agent-check verify: failed round #{record["failed_rounds"]} of #{Evidence::ROUNDS_LIMIT}."
        if record["failed_rounds"] >= Evidence::ROUNDS_LIMIT
          @stdout.puts "STOP: #{record["failed_rounds"]} verification rounds in a row failed. Don't try another fix on your own: " \
            "tell a human what fails, what you tried and your best hypothesis, and ask how to continue."
        end
        return 1
      end

      @stdout.puts "agent-check verify: evidence written to #{Evidence::PATH} (fingerprint #{before[0, 12]}). " \
        "Optional commit stamp: git commit --trailer \"$(bin/agent-check stamp)\""
      0
    end

    def stamp
      evidence = Evidence.new(root)
      status = evidence.status(Configuration.load(root).base_branch)
      unless status.ok
        @stderr.puts "agent-check stamp: #{status.message}"
        return 1
      end

      @stdout.puts evidence.trailer(Evidence.load(root))
      0
    end

    def review_context(argv)
      options = {}
      OptionParser.new do |opts|
        opts.on("--base BRANCH") { |base| options[:base] = base }
      end.parse!(argv)
      return usage_error("unexpected argument: #{argv.join(" ")}") if argv.any?

      @stdout.print ReviewContext.new(root: root, base_branch: options[:base] || Configuration.load(root).base_branch).to_s
      0
    rescue OptionParser::ParseError => e
      usage_error(e.message)
    end

    def parse_options(argv, verify: false)
      options = {}
      parser = OptionParser.new do |opts|
        opts.banner = "Usage: bin/agent-check [options]\n       bin/agent-check verify [--base BRANCH] [--verbose]\n       bin/agent-check stamp\n       " \
          "bin/agent-check review-context [--base BRANCH]\n       bin/agent-check hook #{HOOKS.keys.join("|")}\n       " \
          "bin/agent-check client-hook CLIENT #{ClientHook::PHASES.join("|")}\n       bin/agent-check verify-install"
        opts.separator ""
        opts.separator "Runs fast checks (#{Checks.default.map(&:check_name).join(", ")}) on the files changed since the merge base."
        opts.separator "verify also runs #{Checks.registry.select(&:verify_only?).map(&:check_name).join(", ")} and writes #{Evidence::PATH}."
        opts.separator "Exit status: 0 when nothing failed, 1 otherwise."
        opts.separator ""
        unless verify
          opts.on("--only CHECKS", Array, "Run only these checks (comma-separated)") { |names| options[:only] = names }
          opts.on("--files FILES", Array, "Check these files instead of the changed files") { |files| options[:files] = files }
        end
        opts.on("--base BRANCH", "Branch to diff against (default: base_branch in config)") { |base| options[:base] = base }
        opts.on("--verbose", "Don't truncate check output") { options[:verbose] = true }
        opts.on("--version", "Print the version") do
          @stdout.puts "agent-check #{VERSION}"
          return 0
        end
        opts.on("-h", "--help", "Print this help") do
          @stdout.puts opts
          return 0
        end
      end
      parser.parse!(argv)
      unknown = Array(options[:only]) - Checks.registry.map(&:check_name)
      return usage_error("unknown check: #{unknown.join(", ")}") if unknown.any?
      return usage_error("unexpected argument: #{argv.join(" ")}") if argv.any?

      options[:files] &&= normalize_files(options[:files])
      options
    rescue OptionParser::ParseError => e
      usage_error(e.message)
    end

    # An explicit --base that doesn't resolve falls back to HEAD (only uncommitted changes);
    # say so instead of silently checking less than asked.
    def warn_unresolved_base(changes, base)
      return if changes.base_found?

      @stderr.puts "agent-check: warning: --base #{base}: neither #{base} nor origin/#{base} exists; comparing against HEAD"
    end

    def usage_error(message)
      @stderr.puts "agent-check: #{message} (see bin/agent-check --help)"
      1
    end

    def normalize_files(files)
      files.map { |file| relative_path(file) || file }.select do |file|
        File.file?(File.join(root, file)).tap { |exists| @stderr.puts "agent-check: skipping #{file}: no such file" unless exists }
      end
    end

    def hook(event)
      handler = HOOKS[event]
      unless handler
        @stderr.puts "agent-check: unknown hook #{event.inspect} (expected #{HOOKS.keys.join(", ")})"
        return 1
      end

      payload = read_hook_payload or return hook_failed(event, "the hook input could not be read")
      send(handler, payload)
    rescue => e
      hook_failed(event, "#{e.class}: #{e.message}")
    end

    # A hook that could not do its job says so and never exits 0: a guard that runs before a
    # tool blocks the call (exit 2), since it could not check it; the others exit 1.
    def hook_failed(event, reason)
      unless BLOCKING_HOOKS.include?(event)
        @stderr.puts "agent-check: #{event} hook failed: #{reason}"
        return 1
      end

      @stderr.puts "agent-check: blocked because the #{event} guard could not run (#{reason}). Fix that, then try again."
      2
    end

    # Before Write/Edit: the migration/schema guard. Blocked calls exit 2 with the reason on
    # stderr (Claude Code blocks the tool call and shows it to the model). No git, no
    # subprocesses.
    def pre_tool_use_hook(payload)
      return hook_failed("pre-tool-use", "no tool_name in hook input") unless payload["tool_name"].is_a?(String) && !payload["tool_name"].empty?
      # Tools that edit nothing are none of the guard's business: allowed without reading the config.
      return 0 unless Guards::MigrationGuard::FILE_TOOLS.include?(payload["tool_name"])

      tool_input = payload["tool_input"]
      file_path = tool_input["file_path"] if tool_input.is_a?(Hash)
      return hook_failed("pre-tool-use", "no tool_input.file_path in hook input") unless file_path.is_a?(String) && !file_path.empty?

      decision = Guards::MigrationGuard.new(root: root, config: Configuration.load(root)).pre_tool_use(payload)
      return 0 if decision.allowed?

      @stderr.puts decision.message
      2
    end

    # Before Bash: block `git push` and `gh pr create` until bin/agent-check verify has passed on
    # this exact change. Reads the evidence file; never runs the checks.
    def pre_shell_hook(payload)
      tool_input = payload["tool_input"]
      command = tool_input["command"] if tool_input.is_a?(Hash)
      return hook_failed("pre-shell", "no tool_input.command in hook input") unless command.is_a?(String)

      message = PullRequestGate.new(root: root).check(command)
      return 0 unless message

      @stderr.puts message
      2
    end

    # After Write/Edit: RuboCop on the edited file only, to stay fast.
    def post_tool_use_hook(payload)
      tool_input = payload["tool_input"]
      file_path = tool_input["file_path"] if tool_input.is_a?(Hash)
      return hook_failed("post-tool-use", "no tool_input.file_path in hook input") unless file_path.is_a?(String) && !file_path.empty?

      file = relative_path(file_path)
      return 0 unless file
      return 0 unless File.file?(File.join(root, file))

      config = Configuration.load(root)
      report_hook(runner(config, [file], ["rubocop"]).call, config)
    end

    # When Claude is about to finish: the full check. `stop_hook_active` means Claude is
    # already continuing because of a Stop hook, so let it stop rather than loop.
    def stop_hook(payload)
      return 0 if payload["stop_hook_active"] == true

      config = Configuration.load(root)
      changes = ChangedFiles.new(root, base_branch: config.base_branch)
      report_hook(runner(config, changes.list, nil, added: changes.added, changes: changes).call, config)
    end

    # Exit 2 with the report on stderr (Claude Code feeds it back to the model) on failure.
    def report_hook(report, config)
      return 0 unless report.failed?

      @stderr.puts report.to_s(max_lines: config.max_output_lines)
      2
    end

    def read_hook_payload
      payload = JSON.parse(RailsAgentHarness.utf8(@stdin.read.to_s))
      return payload if payload.is_a?(Hash)

      @stderr.puts "agent-check: hook input is not a JSON object"
      nil
    rescue JSON::ParserError
      @stderr.puts "agent-check: invalid hook input JSON"
      nil
    end

    def runner(config, files, only, added: nil, changes: nil)
      checks = only ? only.map { |name| Checks.find(name) } : Checks.default
      Runner.new(root: root, config: config, profile: AppDetector.new(root).detect, files: files, added: added, changes: changes, checks: checks)
    end

    # The project root: the one passed to .start, else $CLAUDE_PROJECT_DIR, else the git top
    # level, else the current directory.
    def root
      @root ||= begin
        dir = @env["CLAUDE_PROJECT_DIR"].to_s
        if dir.empty?
          output, status = Open3.capture2e("git", "rev-parse", "--show-toplevel")
          dir = status.success? ? RailsAgentHarness.utf8(output).strip : Dir.pwd
        end
        File.expand_path(RailsAgentHarness.utf8(dir))
      end
    end

    # `path` relative to the project root, or nil when it is outside it.
    def relative_path(path)
      Paths.relative(path, root)
    end
  end
end
