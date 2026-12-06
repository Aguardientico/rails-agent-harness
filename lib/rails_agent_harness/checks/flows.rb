# frozen_string_literal: true

require "rails_agent_harness/feature_map"

module RailsAgentHarness
  module Checks
    # Runs the tests for user flows touched by changed files. Each test file runs on its own and
    # must show, in the summary RSpec or Minitest prints, that at least one example ran: an
    # exit status of 0 with nothing run (an empty file, every example skipped, pending or
    # filtered out) verifies no flow.
    class Flows < Base
      include TestExecution

      check_name "flows"
      verify_only!

      def call
        return skip("disabled in config/agent_harness.yml") unless enabled?

        map = FeatureMap.load(root)
        return skip("no #{FeatureMap::PATH} (map user flows with bin/rails g agent_harness:flow)") unless map

        flows = map.affected(touched_files)
        return skip(unaffected_summary(map)) if flows.empty?

        missing = missing_tests(flows)
        return failure(pluralize(missing.size, "missing flow test"), missing) unless missing.empty?

        label = "#{pluralize(flows.size, "flow")} (#{flows.map(&:id).join(", ")})"
        if profile.test_framework == :none && !configured_command
          return failure("no test framework detected to run #{label}; install RSpec or Minitest, or set checks.flows.command in config/agent_harness.yml")
        end

        tests = flows.flat_map(&:tests).uniq
        ran = 0
        problems = tests.flat_map do |test|
          result = run(command + [test], separate_stderr: true)
          next failed_run(test, result) unless result.success?

          count, idle = example_counts(result.stdout)
          ran += count.to_i
          not_run(test, count, idle)
        end
        return failure(pluralize(problems.size, "problem"), problems) unless problems.empty?

        pass("#{label}, #{pluralize(tests.size, "test file")}, #{pluralize(ran, "example")} ran")
      rescue ConfigurationError => e
        failure(e.message)
      end

      private

      def configured_command
        command = config.check_command(name) || config.check_command("tests")
        command && Shellwords.split(command)
      end

      def unaffected_summary(map)
        count = map.unmapped(files).size
        return "no flow affected" if count.zero?

        "no flow affected; #{count} user-facing files in no flow"
      end

      def failed_run(test, result)
        details = test_failures(result.output)
        details.empty? ? ["#{test}: exit status #{result.exit_status}", *tail(result.output)] : details
      end

      # Why a run that exited 0 doesn't count: nothing shows that an example of `test` ran.
      def not_run(test, count, idle)
        if count.nil?
          ["#{test}: the test command printed no RSpec or Minitest summary, so nothing shows that an example ran; make it print one"]
        elsif count.zero?
          found = idle.zero? ? "it has no examples, or all were filtered out" : "#{pluralize(idle, "example")} skipped or pending"
          ["#{test}: no example ran (#{found}); a flow test must run at least one example"]
        else
          []
        end
      end

      def missing_tests(flows)
        flows.flat_map do |flow|
          flow.tests.filter_map do |path|
            next if File.file?(File.join(root, path))

            "flow #{flow.id}: missing #{path}; write the test, or fix tests: in #{FeatureMap::PATH}"
          end
        end
      end
    end
  end
end
