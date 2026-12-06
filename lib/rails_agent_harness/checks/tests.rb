# frozen_string_literal: true

module RailsAgentHarness
  module Checks
    module TestExecution
      RSPEC_FAILURE = %r{\Arspec \./\S+:\d+}
      ANSI = /\e\[[\d;]*m/
      RSPEC_COUNTS = /^(\d+) examples?, \d+ failures?(?:, (\d+) pending)?(?:, \d+ errors? occurred outside of examples)?$/
      RSPEC_JSON_COUNTS = /"summary":\{"duration":[\d.e+-]+,"example_count":(\d+),"failure_count":\d+,"pending_count":(\d+),"errors_outside_of_examples_count":\d+\}/
      MINITEST_COUNTS = /^(\d+) (?:runs|tests), \d+ assertions, \d+ failures, \d+ errors, (\d+) skips$/
      MINITEST_HEADER = /\A(Failure|Error):\z/
      MINITEST_RERUN = %r{\Abin/rails test \S+:\d+\z}

      private

      def run_tests(tests, summary)
        result = run(command + tests)
        return pass(summary) if result.success?

        details = test_failures(result.output)
        return failure("exit status #{result.exit_status}", tail(result.output)) if details.empty?

        failure(pluralize(details.size, "failure"), details)
      end

      def test_failures(output)
        (framework == :rspec) ? rspec_failures(output) : minitest_failures(output)
      end

      # [examples that ran, examples skipped or pending] from the RSpec or Minitest summary in
      # `output`, the command's stdout (a whole line, colours aside; or the summary of RSpec's JSON formatter), or
      # nil when it has none. A run split over several processes prints several summaries;
      # the one with the most examples that ran counts.
      def example_counts(output)
        text = output.gsub(ANSI, "").gsub(/[ \t\r]+$/, "")
        summaries = text.scan(RSPEC_COUNTS) + text.scan(RSPEC_JSON_COUNTS) + text.scan(MINITEST_COUNTS)
        summaries.map { |total, idle| [total.to_i - idle.to_i, idle.to_i] }.max_by(&:first)
      end

      def framework
        return profile.test_framework unless profile.test_framework == :none

        File.directory?(File.join(root, "spec")) ? :rspec : :minitest
      end

      def command
        return configured_command if configured_command
        return ["bin/rails", "test"] if framework == :minitest
        return ["bin/rspec"] if executable?("bin/rspec")

        %w[bundle exec rspec]
      end

      def rspec_failures(output)
        output.lines.map(&:strip).grep(RSPEC_FAILURE)
      end

      def minitest_failures(output)
        lines = output.lines.map(&:strip)
        lines.each_with_index.filter_map do |line, index|
          next unless line.match?(MINITEST_HEADER)

          test = lines[index + 1].to_s.delete_suffix(":")
          location = test[/\[(.+?)\]\z/, 1] || lines[(index + 2)..].find { |rest| rest.match?(MINITEST_RERUN) }&.split&.last
          test = test.sub(/\s*\[.+?\]\z/, "")
          location ? "#{line} #{test} [#{location}]" : "#{line} #{test}"
        end
      end
    end

    # Runs the tests mapped to the changed files.
    #
    # | Changed file                           | RSpec                            | Minitest                                       |
    # |----------------------------------------|----------------------------------|------------------------------------------------|
    # | spec/**/*_spec.rb / test/**/*_test.rb  | itself                           | itself                                         |
    # | app/<dir>/<path>.rb                    | spec/<dir>/<path>_spec.rb        | test/<dir>/<path>_test.rb                      |
    # | app/controllers/<path>_controller.rb   | also spec/requests/<path>_spec.rb | also test/integration/<path>_test.rb          |
    # | app/views/<resource>/**                | spec/requests/<resource>_spec.rb | test/controllers/<resource>_controller_test.rb |
    # | lib/<path>.rb                          | spec/lib/<path>_spec.rb          | test/lib/<path>_test.rb                        |
    # | anything else (migrations, config, ...) | none                            | none                                           |
    #
    # Only test files that exist are kept, without duplicates.
    class Tests < Base
      include TestExecution

      check_name "tests"

      def self.map(files, framework:, root:)
        mapped = files.flat_map { |file| candidates(file, framework) }
        mapped.uniq.select { |path| File.file?(File.join(root.to_s, path)) }
      end

      def self.candidates(file, framework)
        rspec = framework == :rspec
        case file
        when %r{\Aspec/.+_spec\.rb\z}, %r{\Atest/.+_test\.rb\z}
          [file]
        when %r{\Aapp/views/(.+)/[^/]+\z}
          rspec ? ["spec/requests/#{$1}_spec.rb"] : ["test/controllers/#{$1}_controller_test.rb"]
        when %r{\Aapp/controllers/(.+)_controller\.rb\z}
          path = $1
          rspec ? ["spec/controllers/#{path}_controller_spec.rb", "spec/requests/#{path}_spec.rb"] : ["test/controllers/#{path}_controller_test.rb", "test/integration/#{path}_test.rb"]
        when %r{\Aapp/(.+)\.rb\z}
          rspec ? ["spec/#{$1}_spec.rb"] : ["test/#{$1}_test.rb"]
        when %r{\Alib/(.+)\.rb\z}
          rspec ? ["spec/lib/#{$1}_spec.rb"] : ["test/lib/#{$1}_test.rb"]
        else
          []
        end
      end

      def call
        return skip("disabled in config/agent_harness.yml") unless enabled?
        return skip("no test framework detected") if profile.test_framework == :none && !configured_command

        tests = self.class.map(files, framework: framework, root: root)
        return skip("no tests mapped to changed files") if tests.empty?

        run_tests(tests, pluralize(tests.size, "test file"))
      end
    end
  end
end
