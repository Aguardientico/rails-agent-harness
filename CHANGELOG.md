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

### Changed

- The packaged `clients.json` manifest lists `skill_dirs` and `skills`, with a
  list of Claude hook entries per event.
- Re-record the demo transcript with the current generated files and check output.

### Fixed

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
