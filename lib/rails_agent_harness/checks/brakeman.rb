# frozen_string_literal: true

require "json"

module RailsAgentHarness
  module Checks
    # Brakeman, failing on every warning it reports, whatever its confidence, and on every
    # scan error (a file it couldn't parse wasn't scanned). Brakeman applies
    # config/brakeman.ignore itself.
    class Brakeman < Base
      check_name "brakeman"

      ARGS = %w[--quiet --no-pager --format json].freeze
      # Only changes here can change Brakeman's findings (it reads the Ruby version from the
      # Gemfile, the lockfile and .ruby-version); anything else skips it to keep hooks fast.
      # Brakeman's exit statuses for a finished scan: clean (or asked not to exit on findings),
      # warnings found, scan errors.
      FINDINGS_STATUS = [0, 3, 7].freeze
      RELEVANT = %r{\A(?:(?:app|config|lib)/|(?:Gemfile(?:\.lock)?|\.ruby-version)\z)}

      def call
        return skip("disabled in config/agent_harness.yml") unless enabled?
        return skip("Brakeman not detected") unless profile.brakeman? || configured_command
        return skip("no app, config, lib, Gemfile or .ruby-version changes") unless touched_files.any?(RELEVANT)

        result = run(command + ARGS, separate_stderr: true)
        report = parse(result.stdout)
        unless report
          return failure("could not read Brakeman's JSON output (exit status #{result.exit_status})", tail(result.output))
        end

        warnings = report.fetch("warnings")
        errors = scan_errors(report)
        if warnings.empty? && errors.empty?
          # Brakeman exits 0 only when it has nothing to report, so any other status with a
          # clean report means Brakeman itself failed.
          return result.success? ? pass : failure("brakeman exited with status #{result.exit_status}", tail(result.output))
        end

        details = warnings.map do |warning|
          "#{warning["file"]}:#{warning["line"]} [#{warning["confidence"]}] #{warning["warning_type"]}: #{warning["message"]}"
        end
        details = details.sort + errors.map { |error| "brakeman error: #{error}" }
        summary = [(pluralize(warnings.size, "warning") if warnings.any?), (pluralize(errors.size, "scan error") if errors.any?)]
        # Any other status next to findings means Brakeman also failed on its own: say so and
        # keep what it printed on stderr.
        unless FINDINGS_STATUS.include?(result.exit_status)
          summary << "exit status #{result.exit_status}"
          details = tail(result.output.delete_prefix(result.stdout)) + details
        end
        failure(summary.compact.join(", "), details)
      end

      private

      def command
        return configured_command if configured_command
        return ["bin/brakeman"] if executable?("bin/brakeman")

        %w[bundle exec brakeman]
      end

      # Brakeman prints the JSON report on stdout (stderr is read separately, so what it prints
      # there can't break parsing). Anything that isn't a report with its scan information and
      # its lists of warnings and errors is unreadable output, never a clean scan.
      def parse(stdout)
        report = JSON.parse(stdout)
        report if report.is_a?(Hash) && report["scan_info"].is_a?(Hash) && report["warnings"].is_a?(Array) && report["warnings"].all?(Hash) && report["errors"].is_a?(Array)
      rescue JSON::ParserError
        nil
      end

      # Messages for what Brakeman couldn't process, such as
      # "app/models/x.rb:3 :: parse error on value ... While processing app/models/x.rb"
      # (`location` is a Brakeman backtrace, not the app file).
      def scan_errors(report)
        report.fetch("errors").map { |error| (error.is_a?(Hash) ? error["error"] : error).to_s.strip }
      end
    end
  end
end
