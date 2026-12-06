# Verify a Rails change end to end

Use `rails-verify` and the verification rules in your client's instructions.

1. Run `bin/agent-check review-context`. Read the base branch rules, flag edits
   to protected files for human review and answer the checklist with evidence.
2. Open `config/agent_harness_features.yml` and identify the affected flows.
   Add a flow for user-facing changes that the map does not cover.
3. Write or update the flow test first when possible. Assert what the user sees.
   Use `rack_test` unless the flow needs JavaScript. For APIs and webhooks, check
   routing, status, headers and body with request or integration tests.
4. Run `bin/agent-check verify` before reporting completion or committing. Fix
   failures and rerun, subject to the three-round rule below.
5. Commit the verified files, optionally with a stamp, then publish. Report
   commands and results, flows exercised, checklist answers and verification gaps.

## Review context

`bin/agent-check review-context [--base BRANCH]` takes `base_branch` from
`config/agent_harness.yml` by default. It reads `REVIEW.md` at the tip of the
local base ref if Git can find a merge base with it, then tries `origin/<base>`.
If neither yields a merge base, it asks a human to confirm the rules and says
why: neither ref exists, or they share no history with `HEAD`. Those are the
only two answers read as "no base". Each ref is first resolved to a commit; a
name that exists and isn't a commit git can read (a ref to a missing object, a
corrupt ref file, a tree), a `git` that exits with anything other than a silent
status 1, is killed or can't be started, raises an error instead. The same rule
holds for `bin/agent-check`, `verify`, `stamp` and the publishing gate. With
`--files`, only a directory that is in no git repository at all falls back to
treating the given files as added. If the
selected ref has no `REVIEW.md`, it reports that.
The working copy is never used. Changes to the policy apply after they merge.

The report lists changed or deleted paths matching these protected patterns.

- `REVIEW.md`, `AGENTS.md`, `GEMINI.md`, `.junie/AGENTS.md`,
  `.github/copilot-instructions.md` and `bin/agent-check`.
- `config/agent_harness{,_features,_clients}.{yml,json}`.
- `.claude/settings.json`, `.codex/hooks.json`, `.cursor/hooks.json`,
  `.gemini/settings.json` and everything under `.github/hooks/` or `.github/workflows/`.
- Anything under `skills/` in `.claude/`, `.agents/`, `.github/`, `.cursor/`,
  `.gemini/`, `.cline/` or `.junie/`. Also `.clinerules/`, `.roo/rules/`,
  `.aiassistant/rules/` and `.aider.agent-harness.yml`.
- `.rubocop.yml`, `.rubocop_todo.yml`, `.standard.yml` and `config/brakeman.ignore`.

Path triggers include deletions. Content triggers scan only added lines in
`.rb`, `.rake` and `.erb` files and use text matches. Either column can trigger a row.

| Trigger | Paths | Added lines |
|---|---|---|
| Migrations | `db/migrate/` | |
| Dependencies | `Gemfile`, `Gemfile.lock` | |
| Background jobs | `app/jobs/` | `perform_later`, `deliver_later`, `perform_async` |
| External calls | | `Net::HTTP`, `Faraday`, `HTTParty`, `RestClient`, `HTTPX`, `Excon`, `URI.open` |
| Routes and controllers | Paths starting with `config/routes.rb` or `app/controllers/` | |
| Models and invariants | `app/models/` | |
| Serialization and parsing | `app/serializers/`, `app/presenters/`, `app/parsers/` | `to_json`, `as_json`, `JSON.parse`, `serialize`, `store_accessor`, `CSV.parse`, `CSV.generate`, `from_xml`, `to_xml` |
| Caching | | `Rails.cache`, `cache_key`, `caches_action`, `fresh_when`, `\bstale\?\b`, or `cache` followed by a space or `(` |
| Configuration | `config/environments/`, `config/initializers/` and `config/{application,database,storage,cable,queue,cache,puma}.{rb,yml}` | |
| Time | | `Time.now`, `Date.today`, `DateTime.now` |
| Tasks and data scripts | `lib/tasks/`, paths starting with `db/seeds`, `script/` | |
| Front end | `app/javascript/`, `app/assets/`, `app/components/`, `app/views/` | |

The checklist items and their triggers are built into the gem; they are prompts
for the reviewer, and an item that doesn't apply is answered as such. Rules
specific to the app belong in `REVIEW.md`, which the app owns. Moving the
checklist text into an app-editable file is left for a later change.

## Feature map and flow generator

Use a top-level `flows` list. Each flow has a unique `id`, a `name` and a `goal`
written as nonempty strings. `as` is an optional string for the user's role.
`paths` is an optional list of relative paths, directories or globs. `tests`
is a nonempty list of exact relative test file paths.

```yaml
flows:
  - id: checkout
    name: Checkout
    as: customer
    goal: Pays for the cart and sees the receipt
    paths:
      - app/controllers/orders_controller.rb
      - app/views/orders/**/*
    tests:
      - spec/system/checkout_spec.rb
```

```sh
bin/rails g agent_harness:flow checkout --as customer \
  --goal "Pays for the cart and sees the receipt" \
  --paths "app/controllers/orders_controller.rb,app/views/orders/**/*"
```

The generator appends the entry and creates a failing test skeleton at
`test/system/checkout_test.rb` for Minitest or `spec/system/checkout_spec.rb`
with `driven_by(:rack_test)` otherwise. It rejects duplicate IDs. Keep `flows`
last in block style when extending a populated map with the generator; when the
new map would not parse, it writes nothing. Commas inside brace globs and
character classes stay in the path: `--paths "app/views/users/{new,edit}.html.erb"`
is one path.

The Minitest skeleton inherits from `ApplicationSystemTestCase`. New Rails 8.1
apps (8.1.2 and later) no longer come with `test/application_system_test_case.rb`,
so the generator creates it with `driven_by :rack_test` when it is missing, as
Rails' own system test generator does. An existing file is the app's and is left
alone: if it drives headless Chrome, so do the flow tests. System tests need the
`capybara` gem, which `rails new` adds to the test group unless system tests are
skipped. The generator stops, without writing anything, when `Gemfile.lock` has
no `capybara`, or when an RSpec app has no `spec/rails_helper.rb` (run
`bin/rails generate rspec:install`). The packaged-gem smoke test runs both
skeletons in a fresh Rails 8.1 app: each must fail on its own message, pass
through `bin/agent-check verify` once written with a count of examples that ran,
and fail the `flows` check again when its example is removed (the test command
still exits 0).

`flows` matches changed and deleted paths, and paths that changed type (a file
replaced by a symlink), against `paths` or `tests`. It fails
if any test file in an affected flow is missing and otherwise runs each unique
test path on its own, so every file has to prove it ran something. A run that
exits 0 only counts when the RSpec summary (`N examples, 0 failures[, P pending]`)
or the Minitest summary (`N runs, ..., S skips`) in its output shows at least one
example that was not skipped or pending. No examples, all of them skipped,
pending or filtered out, or no summary at all (a custom command that prints
none) fail the check, and the passing summary reports how many examples ran.
The count is that of the whole run, so a `checks.flows.command` must run only the
file appended to it: a command that names other test files of its own would let
their examples count for an empty flow test. An
affected flow with no test framework and no command to run it fails too. If no flow matches, it skips and reports the number of existing
unmapped user-facing files when applicable. `checks.flows.command`, else
`checks.tests.command`, overrides the detected test runner, with the selected
test paths appended.

## Test hygiene and examples

`test_hygiene` scans added lines in `spec/**/*.rb`, `test/**/*.rb` and `Gemfile`
(whole selected files with `--files`). Ruby files are tokenized, so strings,
`%q{}` literals, heredocs and comments never count, while code interpolated in
a string does. Retry patterns are numeric `retry:` or `:retry =>` metadata among
the arguments of an RSpec example or group (`it`, `describe`, `context`,
`scenario` and their `f`/`x` forms, on one line or several), `RSpec::Retry`,
`Minitest::Retry`, requiring `rspec/retry` or `minitest/retry`, and `Gemfile`
declarations of `rspec-retry` or `minitest-retry`. `retry:` elsewhere, such as
`sidekiq_options retry: 5` or `have_attributes(retry: 3)`, is not flagged. The
arguments are followed by tokens, not parsed: a `retry:` option of a method
called among an example's arguments is flagged too, and a block passed inside
them ends the search.

Tests that a change stops from running are flagged the same way, on the added
line: calls to `skip` and `pending` at the start of a statement (RSpec and
Minitest); `xit`, `xspecify`, `xexample`, `xscenario`, `xdescribe`, `xcontext`
and `xfeature`; an example (`it`, `specify`, `scenario`, and `example` with a single argument)
with a description and no block, which RSpec reports as pending (on any line of
its declaration); `skip`, `pending` and
`focus` metadata on an example or group (`:skip`, `skip: "why"`,
`:focus => true`; `false` and `nil` switch it off); `fit`, `fdescribe` and the
other `f` forms; and a bare `focus` (minitest-focus). Focus counts because it
keeps every other test from running. Names that only look alike are left alone:
methods on another object, local variables, hash keys nested in an argument,
FactoryBot attributes such as `pending { true }`, strings and comments. A
test file that can't be tokenized (an unknown `# encoding:`) is reported as a
problem. Use Capybara waits, `travel_to`, `perform_enqueued_jobs` and
stubbed HTTP. Give tests their own data.

Use seeded `Random` and your existing test framework. Include the seed in failures.
Check invariants, round trips (`nil`, empty, Unicode and boundary values) or idempotency.

```ruby
it "totals the line items" do
  seed = Integer(ENV.fetch("PROPERTY_SEED", "1729"))
  random = Random.new(seed)
  100.times do
    lines = Array.new(random.rand(0..5)) { {quantity: random.rand(1..10), unit_cents: random.rand(0..10_000)} }
    expected = lines.sum { |line| line[:quantity] * line[:unit_cents] }
    expect(Order.new(lines_attributes: lines).total_cents).to eq(expected), "PROPERTY_SEED=#{seed}"
  end
end
```

For differential tests, compare old and new on the same inputs. Use the same
queries on a data copy for backfills and the same requests and fixtures for
upgrades. Normalize volatile fields and list expected differences.

```ruby
it "preserves the public receipt fields" do
  seed = Integer(ENV.fetch("DIFFERENTIAL_SEED", "1730"))
  random = Random.new(seed)
  100.times do
    input = {total_cents: random.rand(0..10_000), currency: "USD"}
    old = LegacyReceipt.serialize(input.dup).except("generated_at")
    new = Receipt.serialize(input.dup).except("generated_at")
    expect(new).to eq(old), "DIFFERENTIAL_SEED=#{seed}, input=#{input.inspect}"
  end
end
```

## Verification evidence and failed rounds

`bin/agent-check verify [--base BRANCH] [--verbose]` runs the registered checks,
including `boot` and `flows`. The boot check defaults to `bin/rails zeitwerk:check`
when a changed or deleted path is under `app/`, `config/`, `lib/` or `db/`, or
is `Gemfile`, `Gemfile.lock` or `config.ru`. It can skip if disabled, inapplicable
or the executable is missing and no command override is set.

`tmp/agent_harness/verification.json` holds the last recorded result.

| Keys | Meaning |
|---|---|
| `version`, `harness` | Record format version (`1`) and harness version |
| `passed` | Boolean, true if no check failed. Checks can skip. |
| `fingerprint` | Full SHA-256 digest of the change |
| `base_branch`, `base_resolved`, `on_base`, `merge_base`, `branch`, `head` | Base branch argument or setting, whether it resolved, whether it is the checked-out branch itself, comparison base, branch and HEAD at recording |
| `verified_at` | UTC timestamp in ISO 8601 format |
| `failed_rounds`, `failed_rounds_by_branch` | Current branch's failure streak and a map of the running streaks (above zero) of local branches that still exist, plus the current detached HEAD when it has one |
| `files` | Number of files in the check report |
| `checks` | Ordered array of `name`, `status` (`pass`, `fail`, `skip`) and `summary` objects. `summary` can be `null`. |

The fingerprint hashes the harness version, the merge base, sorted changed
paths (including type changes and untracked files) with working-tree content
digests, symlink targets or `missing`, and executable flags, and sorted deleted paths. It excludes `tmp/agent_harness/`. A change to
any input can invalidate it. Staging or committing the same change with the
same merge base keeps it because HEAD and index state are outside the digest.
If fingerprints before and after the checks differ, `verify` exits 1 and keeps
any previous record. Edits reverted before the final snapshot can go undetected.

A run on the base branch itself, or without a resolvable base, prints a warning
that says which (and why the base didn't resolve) and records `base_resolved`
and `on_base`; `stamp` and the gate reject that evidence because it compared
nothing. Verify on a branch made from the base. Evidence whose base branch has
stopped resolving since the verify is rejected as well. A git failure is not
"no base": it stops `verify` before any evidence is written, and it stops the
count of failed rounds from being reset when the branch list can't be read.

A recorded failure prints `failed round N of 3`. A pass resets that branch's
count, and switching branches preserves each branch's count. The CLI prints
`STOP` from round three and still accepts invocations. Stop editing after three
failed verify rounds or three failures of the same test. Tell a human what
failed, what you tried and your best hypothesis.

The evidence is a cooperative record, not a security boundary. It is a local,
unsigned file: whoever can write `tmp/agent_harness/verification.json` can forge
a passing record, and deleting it restarts the failed-round count (the gate then
denies publishing for lack of evidence until `verify` passes again). Don't
write or delete it by hand; CI, which runs the checks itself, is what a merge
should depend on.

## Publishing and commit stamps

For `git push` and `gh pr create` (or its alias `gh pr new`), the gate requires
a clean tree and matching passing evidence. It checks `git diff HEAD` and non-ignored untracked paths,
excluding `tmp/agent_harness/`. The gate and `stamp` recompute the fingerprint
using the record's `base_branch`, including a `verify --base` override.

| Client | Event and tool | Command field | Deny response |
|---|---|---|---|
| Claude Code | `PreToolUse`, `Bash` | `tool_input.command` | Exit 2 with reason on stderr |
| Codex CLI | `PreToolUse`, `Bash` | `tool_input.command` | `hookSpecificOutput` with `hookEventName: "PreToolUse"`, `permissionDecision: "deny"` and `permissionDecisionReason` |
| Copilot | `preToolUse`, `bash` or `powershell` | `toolArgs.command` | Top-level `permissionDecision: "deny"` and `permissionDecisionReason` |
| Cursor Agent | `preToolUse`, `Shell` (matcher `^Shell$`) | `tool_input.command` | `permission: "deny"`, `user_message` and `agent_message` |
| Gemini CLI | `BeforeTool`, `run_shell_command` | `tool_input.command` | `decision: "deny"` and `reason` |

The four JSON adapters emit the denial on stdout and exit 0.
Copilot reads `command` under `toolArgs`, whose type is `unknown` in the reference.
The installed hook runner uses `bash`. Cursor's shell gate was checked on
2026-12-02 against the page that `cursor.com/docs/hooks` redirects to; it has
not been run in a live Cursor session, so treat it as experimental.
[Client audit](agent-clients.md#primary-clients).

The gate compares local evidence, without running checks or inspecting the refs
the command will publish. A command line that commits and pushes at once is
blocked, because the tree is dirty when the hook runs: commit first, then push. Its heuristics see only the shell command line.
They follow the commands a shell would run from it: separators, groups, command
substitutions (also inside double quotes) and the script passed to `sh -c`,
`bash -c` (zsh, dash, ksh) or `eval`. Quoted text that no shell runs, such as a
commit message, and shell comments are ignored. Quotes nested inside a
substitution that is itself inside double quotes (`"$(git -C "$dir" push)"`),
heredocs, shell variables and aliases that expand to
a publishing command, script files, MCP tools and the web UI can publish outside
that check. A publishing
command the gate cannot check (a broken `config/agent_harness.yml`, a failing
`git`, an unreadable evidence file, hook input it cannot read) is denied with
the reason. A hook that cannot start, or that times out, remains subject to
client policy. `guards.pull_request.enabled: false`
disables the gate. CI remains the gate for merging. Use `bin/agent-check verify`
in CI if you need the boot and flow checks there.

`bin/agent-check stamp` exits 1 without current passing evidence. Otherwise it
prints a trailer for `git commit -m "..." --trailer "$(bin/agent-check stamp)"`.

```text
Verified-by: bin/agent-check verify <version> pass=<names> skip=<names> fingerprint=<12 hex>
```

The gate reads the JSON record. The trailer omits empty groups and joins names with commas.

## Process rules

- Verify before reporting completion, committing or publishing. Report evidence and gaps.
- Stop after three failed rounds and ask a human how to continue.
- Fix flaky tests at the root cause or remove them with the reason in the commit.
  Avoid sleeps, test retries and rerunning until green.
- Keep review rules, existing flow assertions, check configuration, hooks and CI
  from being weakened to pass a change. Propose corrections separately for human review.
- After the same kind of miss is caught twice, propose a dated one-line rule in
  `REVIEW.md` with the miss behind it. Track when it last caught something.
  Prune quarterly or above about 20 rules. Remove rules that have caught nothing
  for six months or are enforced by a check.
