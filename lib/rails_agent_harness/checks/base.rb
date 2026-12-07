# frozen_string_literal: true

require "shellwords"

module RailsAgentHarness
  module Checks
    # A check gets the project root, the loaded Configuration, the AppProfile, the files to
    # look at (root-relative), a CommandRunner and, when known, the files added since the merge
    # base (`added`) and the ChangedFiles they came from (`changes`), nil otherwise, and returns
    # a CheckResult from #call.
    class Base
      class << self
        # The check's name in output, `--only` and config/agent_harness.yml. (Not `name`,
        # which would shadow Module#name.)
        def check_name(value = nil)
          value ? @check_name = value : @check_name
        end

        # Slow checks that only `bin/agent-check verify` (or `--only`) runs, never hooks.
        def verify_only!
          @verify_only = true
        end

        def verify_only? = @verify_only == true
      end

      attr_reader :root, :config, :profile, :files, :runner, :added, :changes

      def initialize(root:, config:, profile:, files:, runner:, added: nil, changes: nil)
        @root = root.to_s
        @config = config
        @profile = profile
        @files = files
        @runner = runner
        @added = added
        @changes = changes
      end

      def name = self.class.check_name

      def call
        raise NotImplementedError, "#{self.class} must implement #call"
      end

      private

      def pass(summary = nil, details = []) = result(:pass, summary, details)

      def failure(summary, details = []) = result(:fail, summary, details)

      def skip(summary) = result(:skip, summary, [])

      def result(status, summary, details)
        CheckResult.new(name: name, status: status, summary: summary, details: details)
      end

      def enabled?
        config.check_enabled?(name)
      end

      def configured_command(check = name)
        command = config.check_command(check)
        command && Shellwords.split(command)
      end

      # The configured command, else the app's binstub when it is executable, else `fallback`.
      def tool_command(binstub, fallback)
        configured_command || (executable?(binstub) ? [binstub] : fallback)
      end

      def executable?(relative)
        path = File.join(root, relative)
        File.file?(path) && File.executable?(path)
      end

      # The checked files plus, when known, every other path that differs from the merge base:
      # deleted files and paths that changed type (a file replaced by a symlink).
      def touched_files
        (files + Array(changes&.all_paths) + Array(changes&.deleted)).uniq
      end

      def run(argv, **options)
        runner.call(*argv, **options)
      end

      # The last `count` non-blank lines of command output.
      def tail(output, count = config.max_output_lines)
        output.lines.map(&:rstrip).reject(&:empty?).last(count)
      end

      def pluralize(count, word)
        "#{count} #{word}#{"s" unless count == 1}"
      end
    end
  end
end
