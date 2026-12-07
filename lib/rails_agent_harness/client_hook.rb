# frozen_string_literal: true

require "json"
require "stringio"
require "rails_agent_harness/guards/migration_guard"
require "rails_agent_harness/pull_request_gate"

module RailsAgentHarness
  class ClientHook
    CLIENTS = %w[codex copilot cursor gemini].freeze
    PHASES = %w[pre gate post stop].freeze
    # The phases that guard a tool call before it runs.
    GUARDS = %w[pre gate].freeze
    SHELL_TOOLS = %w[Bash bash powershell Shell run_shell_command].freeze

    def self.known?(client, phase) = CLIENTS.include?(client) && PHASES.include?(phase)

    def initialize(root:, stdout:, stderr:)
      @root = root
      @stdout = stdout
      @stderr = stderr
    end

    # `input` is the hook's stdin (an IO, read here so a failing read is handled like any
    # other failure) or its contents.
    def call(client, phase, input)
      raise ArgumentError, "unknown client hook" unless self.class.known?(client, phase)

      input = input.read if input.respond_to?(:read)
      payload = JSON.parse(RailsAgentHarness.utf8(input.to_s))
      raise ArgumentError, "hook input must be an object" unless payload.is_a?(Hash)
      # Without the tool's name a guard can't tell whether the call is its business.
      raise ArgumentError, "no tool name in hook input" if GUARDS.include?(phase) && !tool_name?(payload)
      return gate(client, payload) if phase == "gate"
      return allow_response(client, phase) if phase == "stop" && (payload["stop_hook_active"] == true || payload.fetch("loop_count", 0).to_i > 0)
      return allow_response(client, phase) if client == "cursor" && phase == "stop" && payload["status"] != "completed"

      message = if phase == "pre"
        guard_message(client, payload)
      else
        check_message(phase, client, payload)
      end
      return allow_response(client, phase) if message.nil? || message.empty?

      answer(client, phase, message)
    rescue => e
      raise unless self.class.known?(client, phase)

      failed(client, phase, e)
    end

    # The answer of a hook that ran out of time, in the client's own protocol: a guard that
    # runs before a tool denies the call, and the others report that nothing was checked the
    # way they report a failed check.
    def timed_out(client, phase, seconds)
      limit = format("%g", seconds)
      message = if GUARDS.include?(phase)
        "agent-check: blocked because the #{phase} guard did not answer within #{limit}s. Try again; " \
          "if it keeps happening, run bin/agent-check by hand to see what is slow."
      else
        "agent-check: the #{phase} check did not finish within #{limit}s, so this change is unchecked. " \
          "Run bin/agent-check yourself and fix what it reports."
      end
      answer(client, (phase == "gate") ? "pre" : phase, message)
    end

    # A guard that could not run never allows the tool call: before a tool runs, the client
    # gets its own denial with the reason (the input itself is never printed, only the error
    # class for malformed input). After the fact there is nothing to deny, so the error goes
    # to stderr with a non-zero status.
    def failed(client, phase, error)
      reason = (error.is_a?(JSON::ParserError) || error.is_a?(ArgumentError)) ? "invalid hook input" : "#{error.class}: #{error.message}"
      unless GUARDS.include?(phase)
        @stderr.puts "agent-check: client hook failed: #{reason}"
        return 1
      end

      answer(client, "pre", "agent-check: blocked because the #{phase} guard could not run (#{reason}). Fix that, then try again.")
    end

    private

    # A shell command that publishes the change, without fresh passing evidence, is denied with
    # the client's pre-tool response. Tools that aren't a shell are not the gate's business.
    def gate(client, payload)
      return allow_response(client, "gate") unless SHELL_TOOLS.include?(tool_name(payload))

      message = PullRequestGate.new(root: @root).check(shell_command(payload))
      message ? answer(client, "pre", message) : allow_response(client, "gate")
    end

    def tool_name(payload) = payload["tool_name"] || payload["toolName"]

    def tool_name?(payload)
      name = tool_name(payload)
      name.is_a?(String) && !name.empty?
    end

    # Prints `message` as the client's own response for `phase`.
    def answer(client, phase, message)
      @stdout.puts JSON.generate(response(client, phase, message))
      0
    end

    def shell_command(payload)
      args = payload["tool_input"] || payload["toolArgs"]
      args = JSON.parse(args) if args.is_a?(String)
      command = args["command"] if args.is_a?(Hash)
      command = command.join(" ") if command.is_a?(Array) && command.all?(String)
      raise ArgumentError, "no command in the shell tool input" unless command.is_a?(String)

      command
    end

    def allow_response(client, phase)
      if client == "cursor" && GUARDS.include?(phase)
        @stdout.puts JSON.generate("permission" => "allow")
      elsif client == "codex" && phase == "stop"
        @stdout.puts JSON.generate({})
      end
      0
    end

    def edits(client, payload)
      tool = tool_name(payload)
      tools = {"write_file" => "Write", "replace" => "Edit", "create" => "Write", "edit" => "Edit",
               "str_replace_editor" => "Edit", "Write" => "Write", "Edit" => "Edit", "Delete" => "Edit"}
      return [] unless tools.key?(tool) || tool == "apply_patch"

      input = payload["tool_input"] || payload["toolArgs"] || {}
      if tool == "apply_patch" && input.is_a?(String) && input.lstrip.start_with?("*** Begin Patch")
        input = {"command" => input}
      elsif input.is_a?(String)
        input = JSON.parse(input)
      end
      raise ArgumentError unless input.is_a?(Hash)
      return [] if tool == "str_replace_editor" && input["command"] == "view"

      if tool == "apply_patch"
        patch = input["command"] || input["input"] || input["patch"]
        raise ArgumentError unless patch.is_a?(String)

        changes = patch.scan(/^[ \t]*\*\*\* (Add|Update|Delete) File: (.+)$/).map do |action, path|
          [(action == "Add") ? "Write" : "Edit", path.strip]
        end + patch.scan(/^[ \t]*\*\*\* Move to: (.+)$/).map { |path| ["Write", path.first.strip] }
        return changes.map { |action, path| [action, edit_path(client, payload, path)] }
      end
      normalized = tools.fetch(tool)
      path = input["file_path"] || input["path"] || input["filePath"]
      raise ArgumentError unless path.is_a?(String) && !path.empty?

      path = edit_path(client, payload, path)
      normalized = "Write" unless File.exist?(File.expand_path(path, @root))
      [[normalized, path]]
    end

    def edit_path(client, payload, path)
      return path unless client == "codex" && payload["cwd"].is_a?(String)

      File.expand_path(path, payload["cwd"])
    end

    # Tools that edit nothing are none of the guard's business, so they are allowed before the
    # configuration is even read (Copilot sends every tool call to this hook).
    def guard_message(client, payload)
      edits = edits(client, payload)
      return if edits.empty?

      guard = Guards::MigrationGuard.new(root: @root, config: Configuration.load(@root))
      edits.filter_map do |tool, path|
        decision = guard.pre_tool_use({"tool_name" => tool, "tool_input" => {"file_path" => path}})
        decision.message unless decision.allowed?
      end.join("\n")
    end

    def check_message(phase, client, payload)
      args = []
      if phase == "post"
        paths = if client == "cursor"
          [payload["file_path"]].compact
        else
          edits(client, payload).map(&:last)
        end
        return if paths.empty?

        args = ["--only", "rubocop", "--files", paths.join(",")]
      end
      output = StringIO.new
      status = CLI.start(args, root: @root, stdin: StringIO.new, stdout: output, stderr: output)
      output.string unless status.zero?
    end

    def response(client, phase, message)
      case client
      when "gemini"
        if phase == "post"
          {"hookSpecificOutput" => {"additionalContext" => message}}
        else
          {"decision" => "deny", "reason" => message}
        end
      when "cursor"
        if phase == "pre"
          {"permission" => "deny", "user_message" => message, "agent_message" => message}
        elsif phase == "stop"
          {"followup_message" => message}
        else
          @stderr.puts message
          {}
        end
      when "copilot"
        if phase == "pre"
          {"permissionDecision" => "deny", "permissionDecisionReason" => message}
        elsif phase == "post"
          {"additionalContext" => message}
        else
          {"decision" => "block", "reason" => message}
        end
      when "codex"
        if phase == "pre"
          {"hookSpecificOutput" => {"hookEventName" => "PreToolUse", "permissionDecision" => "deny", "permissionDecisionReason" => message}}
        else
          {"decision" => "block", "reason" => message}
        end
      end
    end
  end
end
