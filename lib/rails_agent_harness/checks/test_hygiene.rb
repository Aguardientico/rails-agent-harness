# frozen_string_literal: true

require "ripper"

module RailsAgentHarness
  module Checks
    # Flags sleeps and retries introduced in tests. Ruby files are tokenized, so strings,
    # heredocs and comments never count, and `retry:` only counts as RSpec metadata (among the
    # arguments of an example or group), not in code such as `sidekiq_options retry: 5`.
    class TestHygiene < Base
      check_name "test_hygiene"

      TEST_FILE = %r{\A(?:spec|test)/.+\.rb\z}
      COMMENT = /\A\s*#/
      LITERAL = %i[on_comment on_embdoc_beg on_embdoc on_embdoc_end on_tstring_content].freeze
      SLEEP = /(?<!:)\bsleep\b(?=[(\s]|\z)/
      RSPEC_DSL = /\A(?:[fx]?(?:it|specify|example|scenario|describe|context|feature)|its|skip|pending)\z/
      BLANK = %i[on_sp on_ignored_nl on_comment].freeze
      RETRY_CONSTANT = /\b(?:RSpec|Minitest)::Retry\b/
      RETRY_LIBRARY = %r{\A(?:rspec|minitest)/retry\z}
      GEM_RETRY = /\bgem\s+["'](?:rspec-retry|minitest-retry)["']/
      SLEEP_MESSAGE = "sleep in a test; wait for a condition (Capybara matchers such as have_content/assert_text, perform_enqueued_jobs, travel_to) or fix the race"
      RETRY_MESSAGE = "retrying hides flaky tests; fix the root cause or delete the test and write why in the commit"

      def call
        return skip("disabled in config/agent_harness.yml") unless enabled?

        test_files = files.select { |file| file == "Gemfile" || file.match?(TEST_FILE) }
        return skip("no changed test files") if test_files.empty?

        details = test_files.flat_map do |file|
          next gemfile_problems(file) if file == "Gemfile"

          tokens = lex(file)
          lines = tokens.group_by { |token| token[0][0] }
          metadata = retry_metadata_lines(tokens)
          added_lines(file).flat_map do |number, _|
            problems(lines.fetch(number, []), metadata.include?(number)).map { |problem| "#{file}:#{number}: #{problem}" }
          end
        rescue ArgumentError, EncodingError => e
          ["#{file}: can't be read as Ruby (#{e.message.lines.first.strip})"]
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

      def gemfile_problems(file)
        added_lines(file).filter_map do |number, line|
          "#{file}:#{number}: #{RETRY_MESSAGE}" if !line.match?(COMMENT) && line.match?(GEM_RETRY)
        end
      end

      # Ripper tokens of the file: [[line, column], type, text, state].
      def lex(file)
        path = File.join(root, file)
        File.file?(path) ? Ripper.lex(RailsAgentHarness.utf8(File.binread(path))) : []
      end

      # Lines with `retry: 2` or `:retry => 2` among the arguments of an RSpec example or group,
      # which run from its name to the block (`do`, or a `{` that isn't a hash argument) or to
      # the end of the statement, on one line or several.
      def retry_metadata_lines(tokens)
        code = tokens.reject { |token| BLANK.include?(token[1]) }
        inside = false
        code.each_with_index.filter_map do |((line, _), type, text), index|
          before = index.zero? ? nil : code[index - 1]
          if type == :on_ident && text.match?(RSPEC_DSL) && example?(code, index)
            inside = true
          elsif %i[on_nl on_semicolon].include?(type) || (type == :on_kw && text == "do") || (type == :on_lbrace && !%i[on_comma on_lparen].include?(before&.[](1)))
            inside = false
          elsif inside && retry_key?(code, index)
            line
          end
        end
      end

      # Whether the identifier at `index` is called as RSpec DSL: bare or on `RSpec`, and not a
      # method of another object, a symbol or a method definition.
      def example?(code, index)
        before = index.zero? ? nil : code[index - 1]
        return true if before.nil?
        return index > 1 && code[index - 2][2] == "RSpec" if before[1] == :on_period

        before[1] != :on_symbeg && !%w[:: def].include?(before[2])
      end

      def retry_key?(code, index)
        _, type, text = code[index]
        following = code[index + 1]
        return following&.[](1) == :on_int if type == :on_label && text == "retry:"

        text == "retry" && index.positive? && code[index - 1][1] == :on_symbeg && following&.[](2) == "=>"
      end

      def problems(tokens, retry_metadata)
        code = tokens.reject { |token| LITERAL.include?(token[1]) }.map { |token| token[2] }.join
        problems = []
        problems << SLEEP_MESSAGE if code.match?(SLEEP)
        problems << RETRY_MESSAGE if retry_metadata || code.match?(RETRY_CONSTANT) || retry_require?(tokens)
        problems
      end

      # `require "rspec/retry"` (or minitest/retry), with or without parentheses.
      def retry_require?(tokens)
        code = tokens.reject { |token| BLANK.include?(token[1]) || token[1] == :on_lparen }
        code.each_with_index.any? do |(_, type, text), index|
          type == :on_ident && text == "require" && (index.zero? || code[index - 1][1] != :on_period) &&
            code[index + 1]&.[](1) == :on_tstring_beg && code[index + 2]&.[](2)&.match?(RETRY_LIBRARY)
        end
      end
    end
  end
end
