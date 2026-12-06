# frozen_string_literal: true

require "ripper"

module RailsAgentHarness
  module Checks
    # Flags sleeps, retries and tests that don't run (skipped, pending or left out by a focused
    # one) introduced in tests. Ruby files are tokenized, so strings, heredocs and comments never
    # count, and `retry:`, `skip:`, `pending:` and `focus:` only count as RSpec metadata (among
    # the arguments of an example or group), not in code such as `sidekiq_options retry: 5`.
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
      EXAMPLE = /\A(?:it|specify|example|scenario)\z/
      DISABLED = /\Ax(?:it|specify|example|scenario|describe|context|feature)\z/
      FOCUSED = /\Af(?:it|specify|example|scenario|describe|context|feature)\z/
      SUPPRESSIONS = %w[skip pending].freeze
      METADATA = {"skip" => :skip, "pending" => :skip, "focus" => :focus}.freeze
      CALLED = %i[on_tstring_beg on_lparen on_const on_symbeg on_lbrace].freeze
      DESCRIBED = %i[on_tstring_beg on_symbeg on_ident on_ivar on_const].freeze
      HASH_OPENERS = %i[on_comma on_lparen on_label on_op on_lbracket on_lbrace].freeze
      OPENERS = {on_lparen: "(", on_lbracket: "[", on_lbrace: "{"}.freeze
      CLOSERS = %i[on_rparen on_rbracket on_rbrace].freeze
      STATEMENT_ENDS = %i[on_nl on_semicolon].freeze
      OFF = %w[false nil].freeze
      SKIP_MESSAGE = "skipped or pending test; make it run and pass, or delete it and write why in the commit"
      FOCUS_MESSAGE = "focused test; focus keeps the rest of the suite from running, remove it"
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
          added = added_lines(file).map(&:first)
          not_run = tests_not_run(tokens).select { |span, _| added.intersect?(span.to_a) }.group_by { |span, _| span.begin }
          (added | not_run.keys).sort.flat_map do |number|
            found = added.include?(number) ? problems(lines.fetch(number, []), metadata.include?(number)) : []
            (found + not_run.fetch(number, []).map(&:last)).uniq.map { |problem| "#{file}:#{number}: #{problem}" }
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
          elsif STATEMENT_ENDS.include?(type) || block_start?(type, text, before)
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
        return false if before[2] == "&."

        before[1] != :on_symbeg && !%w[:: def].include?(before[2])
      end

      # [lines, message] for the tests that won't run: `xit`/`xdescribe`, `fit`/`fdescribe`,
      # calls to `skip`, `pending` and (minitest-focus) `focus`, an example without a body, and
      # `skip`, `pending` or `focus` metadata that isn't switched off with false or nil. `lines`
      # is the range of lines that make it so: one line, or all the lines of the declaration
      # of an example without a body.
      def tests_not_run(tokens)
        code = tokens.reject { |token| BLANK.include?(token[1]) }
        first = tokens.reject { |token| token[1] == :on_sp }.group_by { |token| token[0][0] }.transform_values { |line| line.first[0] }
        found = []
        call = nil
        code.each_with_index do |(position, type, text), index|
          line = position[0]
          before = index.zero? ? nil : code[index - 1]
          following = code[index + 1]
          if type == :on_ident && example?(code, index)
            statement = first[line] == position || [";", "{", "do", "|", "then"].include?(before&.[](2))
            computed = %i[on_ident on_ivar].include?(following&.[](1)) && following[0][0] == line && (statement || before&.[](1) == :on_period)
            called = CALLED.include?(following&.[](1)) || following&.[](2) == "do" || computed
            if called && text.match?(DISABLED)
              found << [line..line, SKIP_MESSAGE]
            elsif called && text.match?(FOCUSED)
              found << [line..line, FOCUS_MESSAGE]
            elsif SUPPRESSIONS.include?(text) && statement && !%i[on_op on_period on_comma on_lbrace].include?(following&.[](1))
              found << [line..line, SKIP_MESSAGE]
            elsif text == "focus" && statement && (following.nil? || STATEMENT_ENDS.include?(following[1]))
              found << [line..line, FOCUS_MESSAGE]
            end
            described = text.match?(EXAMPLE) && described?(code, index)
            if described || (called && text.match?(RSPEC_DSL))
              call = {line: line, body: !described, parenthesized: following[1] == :on_lparen, open: [], single: text == "example"}
              next
            end
          end
          next unless call

          block = block_start?(type, text, before)
          if block || STATEMENT_ENDS.include?(type)
            found << [call[:line]..before[0][0], SKIP_MESSAGE] unless block || call[:body]
            call = nil
          elsif OPENERS.key?(type)
            call[:open] << ((type == :on_lbrace && %i[on_label on_op].include?(before&.[](1))) ? "value" : OPENERS.fetch(type))
          elsif CLOSERS.include?(type)
            call[:open].pop
          elsif (type == :on_op && text == "&" && %i[on_comma on_lparen].include?(before&.[](1))) || (type == :on_comma && call[:single])
            call[:body] = true
          elsif (kind = metadata(code, index, call))
            found << [line..line, (kind == :skip) ? SKIP_MESSAGE : FOCUS_MESSAGE]
          end
        end
        found << [call[:line]..code.last[0][0], SKIP_MESSAGE] if call && !call[:body]
        found
      end

      # Whether the example word at `index` is called with a description (`it "pays"`,
      # `it(description)`, `it description`, `it :pays`), which makes it pending when no block
      # follows. A bare `it` is Ruby's block parameter, or an example with a block. `example`
      # only counts with a single argument: other DSLs (rswag) call it with several and no block.
      def described?(code, index)
        following = code[index + 1]
        return false unless following
        return code[index + 2] && code[index + 2][1] != :on_rparen if following[1] == :on_lparen

        DESCRIBED.include?(following[1]) && following[0][0] == code[index][0][0]
      end

      # Whether the token opens the block of an RSpec call: `do`, or a `{` that isn't a hash
      # among its arguments.
      def block_start?(type, text, before)
        (type == :on_kw && text == "do") || (type == :on_lbrace && !HASH_OPENERS.include?(before&.[](1)))
      end

      # :skip or :focus when the token at `index` starts metadata that keeps tests from running
      # (`skip: "why"`, `:pending`, `:focus => true`) among the arguments of the RSpec call
      # after its description (`describe :pending do` describes a method), and not inside a
      # nested call, array or hash value.
      def metadata(code, index, call)
        nesting = call[:open].drop((call[:parenthesized] && call[:open].first == "(") ? 1 : 0)
        return unless nesting.empty? || nesting == ["{"]

        _, type, text = code[index]
        if type == :on_label
          METADATA[text.delete_suffix(":")] unless OFF.include?(code[index + 1]&.[](2))
        elsif type == :on_symbeg && %i[on_comma on_lbrace].include?(code[index - 1][1])
          after = code[index + 2]
          on = if after&.[](2) == "=>"
            !OFF.include?(code[index + 3]&.[](2))
          elsif code[index - 1][1] == :on_lbrace
            false
          else
            after.nil? || after[2] == "do" || %i[on_comma on_rparen on_lbrace on_nl on_semicolon].include?(after[1])
          end
          METADATA[code[index + 1]&.[](2)] if on
        end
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
