# frozen_string_literal: true

require "yaml"
require "rails/generators"
require "rails_agent_harness"
require "rails_agent_harness/app_detector"
require "rails_agent_harness/feature_map"

module AgentHarness
  module Generators
    # Adds a user flow to config/agent_harness_features.yml and a failing system test skeleton
    # for it, so the flow is verified end to end from the first change.
    class FlowGenerator < Rails::Generators::NamedBase
      source_root File.expand_path("templates", __dir__)

      desc "Adds a user flow to config/agent_harness_features.yml and a system test skeleton for it."

      class_option :as, type: :string, default: "user", desc: "Who the user is (visitor, customer, admin, ...)"
      class_option :goal, type: :string, desc: "What the user wants and sees, in one sentence"
      class_option :paths, type: :array, default: [], desc: "Files behind the flow (globs or directories, comma-separated)"

      SYSTEM_TEST_CASE = "test/application_system_test_case.rb"

      def self.exit_on_failure? = true

      def check_flow
        map = RailsAgentHarness::FeatureMap.load(destination_root)
        raise Thor::Error, "flow #{flow_id} already exists in #{RailsAgentHarness::FeatureMap::PATH}" if map&.flows&.any? { |flow| flow.id == flow_id }
        raise Thor::Error, "no test framework detected (RSpec or Minitest); install one before adding flows" if framework == :none
        raise Thor::Error, "#{test_path} already exists; add the flow to #{RailsAgentHarness::FeatureMap::PATH} by hand to reuse it" if File.exist?(File.join(destination_root, test_path)) || File.symlink?(File.join(destination_root, test_path))
        raise Thor::Error, "system tests need Capybara, and Gemfile.lock doesn't have it; add gem \"capybara\" to the test group, run bundle install and try again" if capybara_missing?
        raise Thor::Error, "spec/rails_helper.rb is missing; run bin/rails generate rspec:install and try again" if framework == :rspec && !File.file?(File.join(destination_root, "spec/rails_helper.rb"))

        candidate = RailsAgentHarness::FeatureMap.parse(updated_map)
        return if candidate.flows.any? { |flow| flow.id == flow_id }

        raise Thor::Error, "#{RailsAgentHarness::FeatureMap::PATH}: can't append a flow (flows: must be the last key, in block style); add it by hand"
      rescue RailsAgentHarness::ConfigurationError => e
        raise Thor::Error, "#{e.message}; fix it before adding a flow"
      end

      def add_flow
        create_file RailsAgentHarness::FeatureMap::PATH, updated_map, force: true
      end

      # New Rails 8.1 apps come without test/application_system_test_case.rb (Rails writes it
      # with the first system test). An existing one is the app's and is left alone.
      def create_system_test_case
        return unless minitest?
        return if File.exist?(File.join(destination_root, SYSTEM_TEST_CASE))

        template "application_system_test_case.rb.tt", SYSTEM_TEST_CASE
      end

      def create_test
        template(minitest? ? "system_test.rb.tt" : "system_spec.rb.tt", test_path)
      end

      private

      def flow_id = file_name.dasherize

      def failure_message = "Write the #{flow_id} flow: act as the #{options[:as]} and assert what they see"

      def updated_map
        @updated_map ||= begin
          full_path = File.join(destination_root, RailsAgentHarness::FeatureMap::PATH)
          existing = File.exist?(full_path) ? File.read(full_path, encoding: "UTF-8") : "flows:\n"
          existing = existing.sub(/^flows:[ \t]*\[\][ \t]*(#.*)?$/) { "flows:#{" #{$1}" if $1}" }
          "#{existing}#{"\n" unless existing.end_with?("\n")}#{entry}"
        end
      end

      def flow_name = file_name.humanize

      def goal = options[:goal].to_s.empty? ? "TODO: what the #{options[:as]} wants and sees" : options[:goal]

      def test_name = "#{options[:as]} #{goal.sub(/\A[A-Z]/, &:downcase)}"

      def framework
        @framework ||= RailsAgentHarness::AppDetector.new(destination_root).detect.test_framework
      end

      def minitest? = framework == :minitest

      def capybara_missing?
        lockfile = File.join(destination_root, "Gemfile.lock")
        File.file?(lockfile) && !File.read(lockfile, encoding: "UTF-8").match?(/^    capybara \(/)
      end

      def test_path
        minitest? ? "test/system/#{file_path}_test.rb" : "spec/system/#{file_path}_spec.rb"
      end

      # Splits a comma-separated list, keeping the commas of brace globs and character
      # classes: "app/views/users/{new,edit}.html.erb" is one path.
      def split_paths(value)
        braces = 0
        in_class = false
        value.each_char.with_object([+""]) do |char, paths|
          if in_class
            in_class = char != "]"
          elsif char == "["
            in_class = true
          elsif char == "{"
            braces += 1
          elsif char == "}" && braces.positive?
            braces -= 1
          end
          (char == "," && braces.zero? && !in_class) ? paths << +"" : paths.last << char
        end
      end

      def entry
        flow = {"id" => flow_id, "name" => flow_name, "as" => options[:as], "goal" => goal,
                "paths" => options[:paths].flat_map { |value| split_paths(value) }.map(&:strip).reject(&:empty?), "tests" => [test_path]}
        YAML.dump([flow]).delete_prefix("---\n").gsub(/^/, "  ")
      end
    end
  end
end
