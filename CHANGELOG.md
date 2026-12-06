# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Install portable rails-review skills and native hooks for Codex CLI, Copilot
  harness (VS Code and coding agent), Cursor Agent and Gemini CLI alongside Claude.
- Add Cline, Roo, Amp and JetBrains instruction/skill adapters and an opt-in Aider
  auto-test configuration, a client manifest and installation digest verification.
- `bin/rails g agent_harness:install` adds `/.claude/settings.local.json` to `.gitignore`
  (also with `--skip-claude-hooks` and `--skip-skills`), keeping existing entries and an
  existing rule for it (`.claude/settings.local.json`, `/.claude/settings.local.json` or
  `**/.claude/settings.local.json`).
- Install the `rails-verify` skill and verification instructions. Seed `REVIEW.md`
  and `config/agent_harness_features.yml` when missing.
- `bin/rails g agent_harness:flow` adds a user flow and a failing system test skeleton
  for RSpec or Minitest.
- `bin/agent-check verify` runs the boot and affected flow tests alongside the fast
  checks, records a fingerprint and reports consecutive failed rounds. `stamp`
  prints a commit trailer from current passing evidence.
- `bin/agent-check review-context` reads the base branch's `REVIEW.md`, flags
  changed review and check configuration files and prints a diff-driven checklist.
- `test_hygiene` flags sleeps and retries added to tests and retry gems in `Gemfile`.
- Shell hooks for Claude Code, Codex CLI, Copilot, Cursor and Gemini CLI gate
  `git push` and `gh pr create` on a clean tree and current passing evidence.

- Hooks keep their own deadline and answer before the client's timeout: each reads that
  timeout from the app's client configuration (the installer's value otherwise), keeps a
  20% margin (2 to 15 seconds) counted from process start, stops its subprocesses when
  the deadline passes and answers in the client's protocol. Pre-edit guards and the
  publishing gate deny the call; post-edit and stop hooks report that nothing was
  checked. `bin/agent-check` now records its start time before loading Bundler, so
  re-run the installer to refresh it.
- Cursor's `preToolUse` hooks set `failClosed: true`, so Cursor blocks the tool call when
  the hook crashes, can't start, times out or prints nothing. Re-running the installer
  adds it to hooks installed earlier (keeping custom timeouts) and `verify-install`
  reports a managed Cursor hook without it. `spec/integration/cursor_hooks_spec.rb` runs
  the installed Cursor commands against the rules of Cursor's hooks reference.
- `test_hygiene` also flags tests a change stops from running: `skip` and `pending`
  calls and metadata, `xit`/`xdescribe` and the other `x` forms, examples without a
  body, and focus (`fit`/`fdescribe`, `focus: true`, `:focus`, minitest-focus).

### Changed

- **Breaking:** the `flows` check runs each flow test file on its own and fails unless
  the RSpec or Minitest summary shows that at least one example ran. An exit status of 0
  with no examples, with every example skipped, pending or filtered out, or with no
  summary in the output passed before. An affected flow with no test framework and no
  command fails instead of being skipped.
- **Breaking:** a failing git command is no longer read as "the base branch doesn't
  exist". Only git's own answer (no such ref, or no shared history with `HEAD`, each
  reported as such) falls back to comparing against `HEAD`; a ref to a missing object, a
  corrupt repository or a `git` that fails, is killed or can't run stops `agent-check`,
  `verify`, `stamp`, `review-context` and the publishing gate with the error. With
  `--files`, only a directory outside any repository falls back; evidence whose base
  branch has stopped resolving is rejected; a failing branch listing no longer resets the
  count of failed rounds.

- The packaged `clients.json` manifest lists `skill_dirs` and `skills`, with a
  list of Claude hook entries per event.
- Re-record the demo transcript with the current generated files and check output.

- **Breaking:** errors, warnings and security findings are no longer dropped in these places.
  - The `brakeman` check fails on every warning Brakeman reports, whatever its confidence
    (Weak ones passed before), and on every scan error (errors in unchanged files passed
    before). It runs Brakeman with its own exit statuses, rejects output that isn't a
    Brakeman report, and also runs when the `Gemfile`, `.ruby-version` or a deleted file
    under `app/`, `config/` or `lib/` is the only change.
  - Unknown keys in `config/agent_harness.yml` are an error (they were warned about and
    ignored), also for `verify-install`. A `Gemfile.lock` that can't be parsed or lists no gems is an error (it read as "no RuboCop,
    no Brakeman" and skipped their checks). `review-context` fails when git can't read
    `REVIEW.md` from the base branch (it read as "no rules"). The install generator fails on
    an existing config it can't load (it used the default base branch) or an unreadable
    `Gemfile.lock`, before writing anything else.
  - Hooks fail closed. The publishing gate denies a `git push` or `gh pr create` it cannot
    check (broken config, failing git, unreadable hook input); it allowed them before. The
    pre-edit guards of every client deny, in the client's protocol, a call they cannot
    check. Claude Code's `pre-tool-use` and `pre-shell` hooks exit 2 in that case, and
    `post-tool-use` and `stop` exit 1 on input they cannot read (all exited 0). The Copilot
    gate command no longer ends with `|| true`.
  - CI: the Rails `main` jobs are required like the rest (no `continue-on-error`), and the
    package file list is compared with `set -euo pipefail` and `diff`, so a failing `tar` or
    `git` can't pass as "no difference".
  - The packaged-gem smoke test requires RuboCop, Brakeman, tests, boot and flows to run in
    every verify of a flow change and asserts its exit status; it left Brakeman out before. Brakeman
    8.1.1 reports Ruby 3.3 before 3.3.14, 3.4 before 3.4.13 and 4.0 before 4.0.10 as
    vulnerable, so the smoke needs a patched Ruby.
  - Standard lints the demo's base and good scenarios and the dummy schema; only the demo's
    deliberately bad change stays out.

### Fixed

- `bin/rails g agent_harness:flow` works in new Rails 8.1 Minitest apps, which since 8.1.2 no
  longer come with `test/application_system_test_case.rb`: the generator creates it with
  `driven_by :rack_test` when missing, so the skeleton fails on its own message, not with
  `LoadError`. It stops when `Gemfile.lock` has no `capybara` or an RSpec app has no
  `spec/rails_helper.rb`, and keeps the commas of brace globs in `--paths`. The smoke test now
  runs the generated Minitest and RSpec flow tests in a fresh Rails 8.1 app, and CI runs it on
  Rails 8.1 and Rails main.
- The publishing gate also catches `gh pr new`, the script passed to `sh -c`, `bash -c` or
  `eval`, and command substitutions, including those inside double quotes.
- `test_hygiene` tokenizes Ruby, so strings, heredocs and comments never count, and `retry:`
  only counts as RSpec example or group metadata (`sidekiq_options retry: 5` is fine).
- `boot` and `flows` also run when a path only changed type (a file replaced by a symlink).
- `failed_rounds_by_branch` keeps only the running streaks of branches that still exist.
- `Runner.new` runs the fast checks by default; `boot` and `flows` stay verify-only.

- Resolve Codex hook commands from the git root and patch paths from the session
  directory; use Gemini's project root for its hook commands. Emit explicit Cursor
  pre-tool and Codex Stop allow JSON, and preserve Gemini tool results when adding
  lint feedback. Filter file-tool hooks, guard Cursor schema deletion and preserve
  unchanged client settings on reinstall.

- Hooks and `bin/agent-check` no longer crash under a non-UTF-8 locale (`LC_ALL=C`) on
  non-ASCII hook input, file names, project paths, file contents or tool output: these are read
  as UTF-8. Before, `hook pre-tool-use` exited 1, which Claude Code treats as non-blocking, so
  the guarded Write/Edit went through.
- The migrations check accepts the migration numbers Rails generates when several migrations
  are created in the same second (e.g. `20261101123460`, seconds past 59); it now checks for a
  valid date at most 24 hours in the future instead of a strict time round-trip.

## [0.1.0] - Unreleased

### Added

- Gem skeleton: `RailsAgentHarness::Configuration` for `config/agent_harness.yml` (defaults,
  deep merge, type checks, warnings for unknown keys), a Railtie, and CI for Ruby 3.3/3.4/4.0
  on Rails 8.1 plus Rails `main`.
- `bin/rails g agent_harness:install`: detects the app's stack (Rails version, RSpec or
  Minitest, database, RuboCop/Standard, Brakeman, schema format) and writes `AGENTS.md` and
  `config/agent_harness.yml`. It never creates or edits any `CLAUDE.md` and prints a note for
  each one that hides `AGENTS.md` (none for a symlink to it). Re-runs only refresh the marked
  block and keep user content.
- `bin/agent-check`: checks the change set since the merge base with RuboCop on changed files,
  Brakeman and the tests mapped to the changed files; plain-text, truncated output; exit
  status 0/1. Claude Code hooks (`PostToolUse` RuboCop on the edited file, `Stop` full check)
  merged into `.claude/settings.json`, and a "Verify your work" section in `AGENTS.md`.
- `rails-review` Claude Code skill (`.claude/skills/rails-review/SKILL.md`) and a matching
  "Rails code review" section in `AGENTS.md`, rendered from one shared checklist (N+1 queries,
  missing indexes, strong parameters, callbacks, transactions, security, tests).
- Migration/schema guard: a `PreToolUse` hook that blocks hand-written migration files and
  hand edits to `db/schema.rb`/`db/structure.sql`, a `migrations` check in `bin/agent-check`
  for every agent, and a "Database changes" section in `AGENTS.md`.
- README, a reproducible before/after demo (`demo/run`, run in CI) and release notes.

[Unreleased]: https://github.com/Aguardientico/rails-agent-harness/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/Aguardientico/rails-agent-harness/releases/tag/v0.1.0
