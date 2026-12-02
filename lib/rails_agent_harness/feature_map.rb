# frozen_string_literal: true

require "yaml"
require "rails_agent_harness"

module RailsAgentHarness
  # Loads user flows and maps changed files to them.
  class FeatureMap
    PATH = "config/agent_harness_features.yml"
    Flow = Data.define(:id, :name, :as, :goal, :paths, :tests)
    USER_FACING = %r{\A(?:app/(?:controllers|views|components|javascript|assets)/|config/routes\.rb\z)}
    GLOB_CHARACTER = /[*?\[{]/

    attr_reader :flows

    def self.load(root)
      path = File.join(root.to_s, PATH)
      return unless File.file?(path)

      parse(File.read(path, encoding: "UTF-8"))
    end

    def self.parse(text)
      data = YAML.safe_load(text, aliases: false, fallback: {})
      raise ConfigurationError, "#{PATH}: expected a mapping at the top level" unless data.is_a?(Hash)

      entries = data["flows"]
      entries = [] if entries.nil?
      raise ConfigurationError, "#{PATH}: flows must be an array" unless entries.is_a?(Array)

      flows = entries.map.with_index(1) { |entry, index| parse_flow(entry, index) }
      duplicate = flows.map(&:id).tally.find { |_, count| count > 1 }&.first
      raise ConfigurationError, "#{PATH}: duplicate flow id #{duplicate.inspect}" if duplicate

      new(flows)
    rescue Psych::Exception => e
      raise ConfigurationError, "#{PATH}: invalid YAML (#{e.message})"
    end

    def self.parse_flow(entry, index)
      location = "#{PATH}: flow #{index}"
      raise ConfigurationError, "#{location} must be a mapping" unless entry.is_a?(Hash)

      %w[id name goal].each do |key|
        raise ConfigurationError, "#{location}: #{key} must be a non-empty string" unless nonempty_string?(entry[key])
      end
      if entry.key?("as") && !entry["as"].is_a?(String)
        raise ConfigurationError, "#{location}: as must be a string"
      end

      paths = entry.fetch("paths", [])
      tests = entry["tests"]
      unless paths.is_a?(Array) && paths.all? { |path| nonempty_string?(path) }
        raise ConfigurationError, "#{location}: paths must be an array of non-empty strings"
      end
      unless tests.is_a?(Array) && !tests.empty? && tests.all? { |test| nonempty_string?(test) }
        raise ConfigurationError, "#{location}: tests must be a non-empty array of non-empty strings"
      end

      Flow.new(id: entry["id"], name: entry["name"], as: entry["as"], goal: entry["goal"], paths: paths, tests: tests)
    end

    def self.nonempty_string?(value) = value.is_a?(String) && !value.empty?

    private_class_method :parse_flow, :nonempty_string?

    def initialize(flows)
      @flows = flows
    end

    def affected(files)
      flows.select { |flow| files.any? { |file| matches?(flow, file) } }
    end

    def unmapped(files)
      files.grep(USER_FACING).reject { |file| flows.any? { |flow| matches?(flow, file) } }
    end

    private

    def matches?(flow, file)
      flow.tests.include?(file) || flow.paths.any? { |pattern| matches_path?(pattern, file) }
    end

    def matches_path?(pattern, file)
      return true if File.fnmatch?(pattern, file, File::FNM_PATHNAME | File::FNM_EXTGLOB)

      !pattern.match?(GLOB_CHARACTER) && (file == pattern || file.start_with?("#{pattern.chomp("/")}/"))
    end
  end
end
