# frozen_string_literal: true

module RailsAgentHarness
  module Checks
    # Flags sleeps and retries introduced in tests.
    class TestHygiene < Base
      check_name "test_hygiene"

      TEST_FILE = %r{\A(?:spec|test)/.+\.rb\z}
      COMMENT = /\A\s*#/
      STRING = /"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'/
      SLEEP = /(?<!:)\bsleep\b(?=[(\s]|\z)/
      TEST_RETRY = %r{retry:\s*\d|:retry\s*=>|RSpec::Retry|Minitest::Retry}
      RETRY_REQUIRE = %r{\brequire\s*\(?\s*["'](?:rspec|minitest)/retry["']}
      GEM_RETRY = /\bgem\s+["'](?:rspec-retry|minitest-retry)["']/
      SLEEP_MESSAGE = "sleep in a test; wait for a condition (Capybara matchers such as have_content/assert_text, perform_enqueued_jobs, travel_to) or fix the race"
      RETRY_MESSAGE = "retrying hides flaky tests; fix the root cause or delete the test and write why in the commit"

      def call
        return skip("disabled in config/agent_harness.yml") unless enabled?

        test_files = files.select { |file| file == "Gemfile" || file.match?(TEST_FILE) }
        return skip("no changed test files") if test_files.empty?

        details = test_files.flat_map do |file|
          added_lines(file).flat_map do |number, line|
            problems(file, line).map { |problem| "#{file}:#{number}: #{problem}" }
          end
        end
        return pass if details.empty?

        failure(pluralize(details.size, "problem"), details)
      end

      private

      def added_lines(file)
        return changes.added_lines(file) if changes

        path = File.join(root, file)
        return [] unless File.file?(path)

        RailsAgentHarness.utf8(File.binread(path)).lines.map.with_index(1) { |line, number| [number, line.chomp] }
      end

      def problems(file, line)
        return [] if line.match?(COMMENT)
        return line.match?(GEM_RETRY) ? [RETRY_MESSAGE] : [] if file == "Gemfile"

        problems = []
        code = line.gsub(STRING, "\"\"").sub(/#.*/, "")
        problems << SLEEP_MESSAGE if code.match?(SLEEP)
        problems << RETRY_MESSAGE if code.match?(TEST_RETRY) || (code.match?(/\brequire\b/) && line.match?(RETRY_REQUIRE))
        problems
      end
    end
  end
end
