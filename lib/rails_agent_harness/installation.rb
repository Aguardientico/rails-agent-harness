# frozen_string_literal: true

require "json"
require "digest"

module RailsAgentHarness
  module Installation
    PATH = "config/agent_harness_clients.json"
    MANIFEST = File.expand_path("../generators/agent_harness/install/templates/clients.json", __dir__)

    def self.instruction_digest(text)
      Digest::SHA256.hexdigest(text.scan(/<!-- BEGIN rails_agent_harness -->.*?<!-- END rails_agent_harness -->/m).join("\n"))
    end

    # The packaged client manifest, parsed anew on each call: callers put its entries into the
    # settings they write.
    def self.manifest = JSON.parse(File.read(MANIFEST, encoding: "UTF-8"))

    # The `hooks` object of a client settings file, or {} when it has none.
    def self.client_hooks(file)
      settings = JSON.parse(File.read(file, encoding: "UTF-8"))
      (settings.is_a?(Hash) && settings["hooks"].is_a?(Hash)) ? settings["hooks"] : {}
    end

    def self.commands(group)
      return [] unless group.is_a?(Hash)

      Array(group.fetch("hooks", [group])).filter_map { |hook| hook["command"] || hook["bash"] if hook.is_a?(Hash) }
    end

    def self.verify(root)
      path = File.join(root, PATH)
      return ["#{PATH}: missing; re-run the installer"] unless File.file?(path)

      expected = JSON.parse(File.read(path, encoding: "UTF-8"))
      unless expected.is_a?(Hash) && expected["version"] == 1 &&
          %w[files instructions hooks].all? { |key| expected[key].is_a?(Hash) } && expected["required"].is_a?(Array)
        return ["#{PATH}: invalid installation manifest"]
      end

      problems = expected.fetch("required").filter_map do |relative|
        "#{relative}: missing installed file" unless installed_file?(root, relative)
      end
      %w[files instructions].each do |kind|
        expected.fetch(kind).each do |relative, digest|
          unless installed_file?(root, relative)
            problems << "#{relative}: missing installed file"
            next
          end
          full_path = File.join(root, relative)
          actual = (kind == "files") ? Digest::SHA256.file(full_path).hexdigest : instruction_digest(File.read(full_path, encoding: "UTF-8"))
          problems << "#{relative}: managed content differs from installation; reconcile it or re-run with --force-client-files for skills/Aider" if actual != digest
          problems << "#{relative}: not executable" if relative == "bin/agent-check" && !File.executable?(full_path)
        end
      end
      expected.fetch("hooks").each do |relative, events|
        unless installed_file?(root, relative)
          problems << "#{relative}: missing installed file"
          next
        end
        begin
          hooks = client_hooks(File.join(root, relative))
          events.each do |event, signatures|
            groups = hooks[event].is_a?(Array) ? hooks[event] : []
            available = groups.flat_map { |group| commands(group) }
            unless signatures.all? { |signature| available.any? { |command| command.is_a?(String) && command.include?(signature) } }
              problems << "#{relative}: missing managed #{event} hook"
            end
          end
        rescue JSON::ParserError
          problems << "#{relative}: invalid JSON"
        end
      end
      problems.concat(fail_open_hooks(root, expected.fetch("hooks")))
    rescue JSON::ParserError, TypeError, NoMethodError
      ["#{PATH}: invalid installation manifest"]
    end

    # Managed hooks that must block the tool call when they crash or time out (Cursor's
    # `failClosed`, as the packaged client manifest sets it) and don't say so, in the client
    # hook files this installation manages. Installations made before the option was used are
    # held to it too.
    def self.fail_open_hooks(root, managed)
      manifest.fetch("clients").each_value.flat_map do |client|
        relative = client.fetch("path")
        next [] unless managed.key?(relative) && installed_file?(root, relative)

        hooks = client_hooks(File.join(root, relative))
        client.fetch("config").fetch("hooks").flat_map do |event, entries|
          installed = hooks[event].is_a?(Array) ? hooks[event].grep(Hash) : []
          entries.select { |entry| entry["failClosed"] == true }.filter_map do |entry|
            command = entry.fetch("command")
            matching = installed.select { |hook| hook["command"].is_a?(String) && hook["command"].include?(command) }
            next if matching.empty? || matching.all? { |hook| hook["failClosed"] == true }

            "#{relative}: the #{event} hook `#{command}` must set \"failClosed\": true, or the client lets the tool call through when the hook fails; set it (the installer adds it when the key is missing)"
          end
        end
      rescue JSON::ParserError
        []
      end
    end

    def self.installed_file?(root, relative)
      return false unless relative.is_a?(String)

      full_path = File.expand_path(relative, root)
      full_path.start_with?(File.expand_path(root) + File::SEPARATOR) && File.file?(full_path)
    end
  end
end
