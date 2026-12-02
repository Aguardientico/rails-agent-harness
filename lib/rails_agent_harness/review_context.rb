# frozen_string_literal: true

require "open3"
require "rails_agent_harness"
require "rails_agent_harness/changed_files"

module RailsAgentHarness
  # What a reviewer needs before judging a change: the review rules as they are on the base
  # branch (so the change cannot rewrite the rules that judge it), the changed files that
  # configure checks, hooks or rules, and a reliability checklist picked by what the diff touches.
  class ReviewContext
    POLICY = "REVIEW.md"

    PROTECTED = [
      %r{\AREVIEW\.md\z}, %r{\AAGENTS\.md\z}, %r{\AGEMINI\.md\z}, %r{\A\.junie/AGENTS\.md\z},
      %r{\Aconfig/agent_harness(_features|_clients)?\.(yml|json)\z}, %r{\Abin/agent-check\z},
      %r{\A\.claude/settings\.json\z}, %r{\A\.codex/hooks\.json\z}, %r{\A\.cursor/hooks\.json\z},
      %r{\A\.gemini/settings\.json\z}, %r{\A\.github/hooks/}, %r{\A\.github/workflows/},
      %r{\A\.github/copilot-instructions\.md\z}, %r{\A\.(claude|agents|github|cursor|gemini|cline|junie)/skills/},
      %r{\A\.(clinerules|roo/rules|aiassistant/rules)/}, %r{\A\.aider\.agent-harness\.yml\z},
      %r{\A\.rubocop(_todo)?\.yml\z}, %r{\A\.standard\.yml\z}, %r{\Aconfig/brakeman\.ignore\z}
    ].freeze

    Trigger = Data.define(:title, :paths, :content, :items)

    TRIGGERS = [
      Trigger.new(
        title: "Migrations", paths: %r{\Adb/migrate/}, content: nil,
        items: [
          "Reversible: `bin/rails db:migrate`, `bin/rails db:rollback` and `bin/rails db:migrate` again all work.",
          "Safe on large tables: no long locks or table rewrites while the app writes; backfill data in batches outside the schema migration.",
          "Deploy order: the code running before and after the migration works with both schemas (add, deploy, backfill, then constrain or remove).",
          "Data changes: compare the same queries or reports before and after on a copy of the data (differential check)."
        ]
      ),
      Trigger.new(
        title: "Dependencies", paths: %r{\AGemfile(\.lock)?\z}, content: nil,
        items: [
          "Read the changelog of every upgraded gem between the old and new versions.",
          "Rails or major upgrades: run the same requests and fixtures on the old and new versions and compare responses, emails and data written (differential test); fix deprecation warnings first.",
          "New gems are maintained, license compatible and install in CI and production."
        ]
      ),
      Trigger.new(
        title: "Background jobs", paths: %r{\Aapp/jobs/}, content: /\b(perform_later|deliver_later|perform_async)\b/,
        items: [
          "Idempotent: performing the job twice (a retry after a timeout) leaves the same result; a test performs it twice.",
          "Records passed as arguments may be gone when it runs; handle it or `discard_on ActiveJob::DeserializationError`.",
          "Expected failures have an explicit `retry_on` (attempts, wait) or `discard_on`.",
          "Enqueued after the transaction commits, never inside one that can roll back."
        ]
      ),
      Trigger.new(
        title: "External calls", paths: nil, content: /\b(Net::HTTP|Faraday|HTTParty|RestClient|HTTPX|Excon|URI\.open)\b/,
        items: [
          "Open and read timeouts are set.",
          "Failures are handled and reported, not swallowed; only idempotent requests are retried, with backoff.",
          "No external call inside a database transaction.",
          "Tests stub the network; the suite makes no real HTTP requests."
        ]
      ),
      Trigger.new(
        title: "Routes and controllers", paths: %r{\A(config/routes\.rb|app/controllers/)}, content: nil,
        items: [
          "Every new action authenticates and authorizes, and loads records scoped to the current user or tenant.",
          "Writes use strong parameters.",
          "A system or request test covers the user flow, and the flow is in config/agent_harness_features.yml.",
          "Changed URLs or parameters don't break existing links, forms, bookmarks or API clients."
        ]
      ),
      Trigger.new(
        title: "Models and invariants", paths: %r{\Aapp/models/}, content: nil,
        items: [
          "Validations are backed by database constraints (NOT NULL, unique index, foreign key).",
          "Rules that must always hold (totals, state transitions, permissions) have a property test over many generated inputs with a fixed, printed seed.",
          "Callbacks don't hide side effects."
        ]
      ),
      Trigger.new(
        title: "Serialization and parsing", paths: %r{\Aapp/(serializers|presenters|parsers)/},
        content: /\b(to_json|as_json|JSON\.parse|serialize|store_accessor|CSV\.(parse|generate)|from_xml|to_xml)\b/,
        items: [
          "Round trip: decoding what was encoded gives back the original value, for generated values including nil, empty, Unicode and boundary values.",
          "Old stored or cached data still decodes after the change."
        ]
      ),
      Trigger.new(
        title: "Caching", paths: nil, content: /\b(Rails\.cache\b|cache_key\b|caches_action\b|fresh_when\b|stale\?)|\bcache[ (]/,
        items: [
          "The cache key includes everything the value depends on (record versions, locale, user or tenant).",
          "The value expires or is invalidated when the data changes."
        ]
      ),
      Trigger.new(
        title: "Configuration", paths: %r{\A(config/(environments|initializers)/|config/(application|database|storage|cable|queue|cache|puma)\.(rb|yml)\z)}, content: nil,
        items: [
          "Every environment still boots (`bin/agent-check verify` runs the boot check).",
          "Secrets come from credentials or ENV; nothing secret is committed."
        ]
      ),
      Trigger.new(
        title: "Time", paths: nil, content: /\b(Time\.now|Date\.today|DateTime\.now)\b/,
        items: ["Use `Time.current`/`Date.current` (time zone aware); tests freeze time with `travel_to`."]
      ),
      Trigger.new(
        title: "Tasks and data scripts", paths: %r{\A(lib/tasks/|db/seeds|script/)}, content: nil,
        items: [
          "Idempotent and resumable: safe to run twice and to restart after a failure.",
          "Works in batches (`find_each`, `in_batches`) and logs progress; destructive tasks have a dry run."
        ]
      ),
      Trigger.new(
        title: "Front end", paths: %r{\Aapp/(javascript|assets|components|views)/}, content: nil,
        items: ["A system test drives the interaction in a browser; it waits with Capybara matchers, never `sleep`."]
      )
    ].freeze

    def initialize(root:, base_branch:)
      @root = root.to_s
      @changes = ChangedFiles.new(@root, base_branch: base_branch)
      @base_branch = base_branch
    end

    def to_s
      [policy_section, protected_section, checklist_section].join("\n\n") + "\n"
    end

    # Changed or deleted files that configure the checks, hooks or review rules.
    def protected_files
      (@changes.list + @changes.deleted).uniq.sort.select { |path| PROTECTED.any? { |pattern| pattern.match?(path) } }
    end

    # [trigger, matching files] for every trigger the change hits.
    def triggered
      TRIGGERS.filter_map do |trigger|
        matched = @changes.list.select do |path|
          trigger.paths&.match?(path) ||
            (trigger.content && path.match?(/\.(rb|rake|erb)\z/) && @changes.added_lines(path).any? { |_, line| trigger.content.match?(line) })
        end
        matched.concat(@changes.deleted.grep(trigger.paths)) if trigger.paths
        [trigger, matched.uniq] if matched.any?
      end
    end

    private

    def policy_section
      base = @changes.base_ref
      unless base
        return "## #{POLICY}\nNeither #{@base_branch} nor origin/#{@base_branch} exists, so the review rules can't be read from the base branch. " \
          "Don't apply #{POLICY} from this checkout (the change could have edited it); ask a human to confirm the rules."
      end

      lines = ["## #{POLICY} from #{base}"]
      content = show(base, POLICY)
      lines << (content ? content.rstrip : "No #{POLICY} on #{base}. The working copy is never used: rules a change adds apply from the next change on.")
      if (@changes.list + @changes.deleted).include?(POLICY)
        lines.push "", "This change edits #{POLICY}. The version above applies to this change; a human must review the edit."
      end
      lines.join("\n")
    end

    def protected_section
      files = protected_files
      return "## Files that judge this change\nNone changed." if files.empty?

      ["## Files that judge this change",
        "These files set the checks, hooks or review rules. A human must review these edits, and a check they weaken or skip is not evidence for this change:",
        *files.map { |path| "- #{path}" }].join("\n")
    end

    def checklist_section
      hits = triggered
      return "## Reliability checklist\nNo reliability triggers matched this change." if hits.empty?

      lines = ["## Reliability checklist", "Answer each item for this change, with evidence (a test, a command and its output, or the line that handles it)."]
      hits.each do |trigger, files|
        shown = files.first(5).join(", ") + ((files.size > 5) ? ", ..." : "")
        lines << "" << "### #{trigger.title} (#{shown})"
        lines.concat(trigger.items.map { |item| "- [ ] #{item}" })
      end
      lines.join("\n")
    end

    # The file's content on `ref`, or nil when `ref` doesn't have it. Any other git failure is
    # an error: it must not read as "there are no review rules".
    def show(ref, path)
      git("ls-tree", "--name-only", ref, "--", path).strip.empty? ? nil : git("show", "#{ref}:./#{path}")
    end

    # stdout of a git command that must succeed (what it prints on stderr is only for the error).
    def git(*args)
      stdout, stderr, status = Open3.capture3("git", *args, chdir: @root)
      raise Error, "git #{args.join(" ")} failed: #{RailsAgentHarness.utf8(stderr).strip}" unless status.success?

      RailsAgentHarness.utf8(stdout)
    end
  end
end
