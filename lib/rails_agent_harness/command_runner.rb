# frozen_string_literal: true

require "rails_agent_harness"
require "rails_agent_harness/processes"

module RailsAgentHarness
  # Runs a command (an argv array, never a shell string) in the project root and captures
  # stdout and stderr together. Checks receive it by injection so specs can pass a fake.
  class CommandRunner
    # `output` is stdout and stderr together; `stdout` is stdout alone when the command was run
    # with `separate_stderr: true`, else the same as `output`.
    Result = Data.define(:output, :exit_status, :duration, :stdout) do
      def initialize(output:, exit_status:, duration:, stdout: output)
        super
      end

      def success? = exit_status == 0
    end

    def initialize(root)
      @root = root.to_s
    end

    def call(*argv, separate_stderr: false)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      if separate_stderr
        stdout, stderr, status = Processes.capture(*command(argv), chdir: @root)
        stdout = RailsAgentHarness.utf8(stdout)
        output = stdout + RailsAgentHarness.utf8(stderr)
      else
        output, status = Processes.capture_merged(*command(argv), chdir: @root)
        output = RailsAgentHarness.utf8(output)
        stdout = output
      end
      Result.new(output: output, exit_status: status.exitstatus || 1, duration: elapsed(started), stdout: stdout)
    rescue SystemCallError => e
      Result.new(output: "#{argv.first}: #{e.message}", exit_status: 127, duration: elapsed(started))
    end

    private

    # `[[exe, exe], *args]`: the array form makes Ruby run `exe` directly even when there are
    # no arguments (a lone string with shell metacharacters would otherwise go to a shell).
    def command(argv)
      [[argv.first, argv.first], *argv.drop(1)]
    end

    def elapsed(started)
      Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    end
  end
end
