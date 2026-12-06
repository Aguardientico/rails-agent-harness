# frozen_string_literal: true

require "json"
require "rails_agent_harness/installation"
require "rails_agent_harness/processes"

module RailsAgentHarness
  # What a client does with a hook that runs out of time is the client's business, and most let
  # the tool call through. So a hook never gets that far: it keeps its own deadline, shorter
  # than the client's, stops what it started and answers itself when the deadline passes.
  class Deadline
    MANIFEST = Installation::MANIFEST
    CLAUDE_SETTINGS = ".claude/settings.json"
    EXPIRED = Object.new.freeze
    # The share of the client's timeout kept back to answer, and its bounds in seconds.
    MARGIN = 0.2
    MARGIN_RANGE = (2..15)
    # Seconds a subprocess gets to end on SIGTERM before SIGKILL, at most.
    GRACE = 0.5

    attr_reader :seconds

    # The deadline of the hook whose command contains `signature` ("bin/agent-check hook stop",
    # "client-hook cursor gate"): the timeout the app's own client configuration
    # gives it, else the one the installer writes, minus the margin. `started` is when the
    # process started (monotonic clock), so the time Ruby and Bundler took counts too.
    def self.for(root:, client:, signature:, started: nil)
      manifest = JSON.parse(File.read(MANIFEST, encoding: "UTF-8"))
      path, defaults = if client == "claude"
        [CLAUDE_SETTINGS, manifest.fetch("claude_hooks")]
      else
        manifest.fetch("clients").fetch(client).values_at("path", "config").then { |file, config| [file, config.fetch("hooks")] }
      end
      timeout = client_timeout(installed_hooks(root, path, client), signature, client) || client_timeout(defaults, signature, client)
      raise Error, "no timeout known for #{signature}" unless timeout

      new(budget(timeout), started: started, grace: [(timeout - budget(timeout)) / 4.0, GRACE].min)
    end

    # How long a hook may run when its client waits `timeout` seconds for it.
    def self.budget(timeout)
      [timeout - (timeout * MARGIN).clamp(MARGIN_RANGE.begin, MARGIN_RANGE.end), timeout / 2.0].max
    end

    # The shortest timeout, in seconds, among the hook entries whose command contains
    # `signature`. Gemini CLI counts in milliseconds; the other clients in seconds.
    def self.client_timeout(hooks, signature, client)
      return unless hooks.is_a?(Hash)

      entries = hooks.values.grep(Array).flatten(1).grep(Hash).flat_map { |group| group["hooks"].is_a?(Array) ? group["hooks"].grep(Hash) : [group] }
      timeouts = entries.filter_map do |entry|
        next unless [entry["command"], entry["bash"]].grep(String).any? { |command| command.delete(%q("')).gsub(/\s+/, " ").include?(signature) }

        value = entry["timeout"] || entry["timeoutSec"]
        next unless value.is_a?(Numeric) && value.positive?

        (client == "gemini") ? value / 1000.0 : value
      end
      timeouts.min
    end

    # The hooks of the app's client configuration, event => entries. Copilot loads every JSON
    # file next to the installed one, so all of them count.
    def self.installed_hooks(root, path, client)
      files = (client == "copilot") ? Dir.glob(File.join(root.to_s, File.dirname(path), "*.json")).sort : [File.join(root.to_s, path)]
      files.each_with_object({}) do |file, hooks|
        settings = JSON.parse(File.read(file, encoding: "UTF-8"))
        next unless settings.is_a?(Hash) && settings["hooks"].is_a?(Hash)

        settings["hooks"].each { |event, entries| hooks[event] = Array(hooks[event]) + entries if entries.is_a?(Array) }
      rescue SystemCallError, JSON::ParserError
        next
      end
    end
    private_class_method :installed_hooks

    def initialize(seconds, started: nil, grace: GRACE)
      @seconds = seconds
      @grace = grace
      @expires_at = (started || now) + seconds
    end

    # The block's value, or EXPIRED when it didn't finish in time. The block runs in its own
    # thread; on expiry its work is abandoned and the caller answers, then calls #stop. When
    # the wait itself is interrupted (the client cancels the hook), the subprocesses are
    # stopped at once.
    def run
      Processes.isolate = true
      worker = Thread.new { yield }
      worker.report_on_exception = false
      finished = worker.join([@expires_at - now, 0].max)
      waited = true
      return worker.value if finished

      expired = true
      Processes.close
      worker.kill
      EXPIRED
    ensure
      unless waited
        Processes.close
        worker&.kill
        Processes.terminate(grace: 0)
      end
      Processes.isolate = false unless expired
    end

    # Stops the subprocesses the abandoned block started. Called after the answer is out, so
    # the client never waits on a subprocess that ignores SIGTERM.
    def stop
      Processes.terminate(grace: @grace)
      Processes.isolate = false
    end

    private

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
