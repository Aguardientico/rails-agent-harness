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

      def self.exit_on_failure? = true

      def check_flow
        map = RailsAgentHarness::FeatureMap.load(destination_root)
        raise Thor::Error, "flow #{flow_id} already exists in #{RailsAgentHarness::FeatureMap::PATH}" if map&.flows&.any? { |flow| flow.id == flow_id }
        raise Thor::Error, "no test framework detected (RSpec or Minitest); install one before adding flows" if framework == :none
        raise Thor::Error, "#{test_path} already exists; add the flow to #{RailsAgentHarness::FeatureMap::PATH} by hand to reuse it" if File.exist?(File.join(destination_root, test_path)) || File.symlink?(File.join(destination_root, test_path))

        candidate = RailsAgentHarness::FeatureMap.parse(updated_map)
        return if candidate.flows.any? { |flow| flow.id == flow_id }

        raise Thor::Error, "#{RailsAgentHarness::FeatureMap::PATH}: can't append a flow (flows: must be the last key, in block style); add it by hand"
      rescue RailsAgentHarness::ConfigurationError => e
        raise Thor::Error, "#{e.message}; fix it before adding a flow"
      end

      def add_flow
        create_file RailsAgentHarness::FeatureMap::PATH, updated_map, force: true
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

      def test_path
        minitest? ? "test/system/#{file_path}_test.rb" : "spec/system/#{file_path}_spec.rb"
      end

      def entry
        flow = {"id" => flow_id, "name" => flow_name, "as" => options[:as], "goal" => goal,
                "paths" => options[:paths].flat_map { |value| value.split(",") }.map(&:strip).reject(&:empty?), "tests" => [test_path]}
        YAML.dump([flow]).delete_prefix("---\n").gsub(/^/, "  ")
      end
    end
  end
end
