# frozen_string_literal: true

module RailsAgentHarness
  module Checks
    # Verifies that the app eager-loads.
    class Boot < Base
      check_name "boot"
      verify_only!

      BOOT_FILE = %r{\A(?:(?:app|config|lib|db)/|(?:Gemfile(?:\.lock)?|config\.ru)\z)}

      def call
        return skip("disabled in config/agent_harness.yml") unless enabled?
        return skip("no app, config, lib or Gemfile changes") unless touched_files.any?(BOOT_FILE)

        command = configured_command
        return skip("bin/rails not found") unless command || executable?("bin/rails")

        result = run(command || %w[bin/rails zeitwerk:check])
        return pass("app boots (eager load)") if result.success?

        failure("exit status #{result.exit_status}", tail(result.output))
      end
    end
  end
end
