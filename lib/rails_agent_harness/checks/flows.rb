# frozen_string_literal: true

require "rails_agent_harness/feature_map"

module RailsAgentHarness
  module Checks
    # Runs the tests for user flows touched by changed files.
    class Flows < Base
      include TestExecution

      check_name "flows"
      verify_only!

      def call
        return skip("disabled in config/agent_harness.yml") unless enabled?
        return skip("no test framework detected") if profile.test_framework == :none && !configured_command

        map = FeatureMap.load(root)
        return skip("no #{FeatureMap::PATH} (map user flows with bin/rails g agent_harness:flow)") unless map

        flows = map.affected(touched_files)
        return skip(unaffected_summary(map)) if flows.empty?

        missing = missing_tests(flows)
        return failure(pluralize(missing.size, "missing flow test"), missing) unless missing.empty?

        tests = flows.flat_map(&:tests).uniq
        ids = flows.map(&:id)
        run_tests(tests, "#{pluralize(flows.size, "flow")} (#{ids.join(", ")}), #{pluralize(tests.size, "test file")}")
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
