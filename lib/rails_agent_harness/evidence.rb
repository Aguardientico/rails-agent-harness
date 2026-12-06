# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "time"
require "rails_agent_harness"
require "rails_agent_harness/changed_files"

module RailsAgentHarness
  # The record `bin/agent-check verify` leaves behind: what was checked, the result, and a
  # fingerprint of the change it checked. The fingerprint hashes the merge base, the contents of
  # every changed file and the names of deleted files, so it stays the same when the verified
  # files are staged or committed and changes when any of them is edited.
  class Evidence
    PATH = "tmp/agent_harness/verification.json"
    ROUNDS_LIMIT = 3

    Status = Data.define(:ok, :message)

    def self.fingerprint(root, changes)
      digest = Digest::SHA256.new
      digest << "rails_agent_harness #{VERSION}\nbase #{changes.merge_base}\n"
      changes.all_paths.each do |path|
        next if own?(path)

        full_path = File.join(root.to_s, path)
        content = if File.symlink?(full_path)
          "symlink #{File.readlink(full_path).dump}"
        elsif File.file?(full_path)
          "#{Digest::SHA256.file(full_path).hexdigest} #{File.executable?(full_path) ? "x" : "-"}"
        else
          "missing"
        end
        digest << "file #{path.dump} #{content}\n"
      end
      changes.deleted.each { |path| digest << "deleted #{path.dump}\n" unless own?(path) }
      digest.hexdigest
    end

    def self.own?(path) = path.start_with?("tmp/agent_harness/")

    def self.load(root)
      path = File.join(root.to_s, PATH)
      return unless File.file?(path)

      data = JSON.parse(File.read(path, encoding: "UTF-8"))
      data if data.is_a?(Hash)
    rescue JSON::ParserError
      nil
    end

    def initialize(root)
      @root = root.to_s
    end

    # Writes the record for `report` and returns it. `failed_rounds` counts consecutive failed
    # runs on the same branch and goes back to 0 on a pass. `failed_rounds_by_branch` only keeps
    # the running streaks of branches that still exist, so it doesn't grow with every branch.
    def write(report:, fingerprint:, changes:, base_branch:)
      previous = self.class.load(@root) || {}
      head = Git.commit(@root, "HEAD")
      branch = Git.ask(@root, "symbolic-ref", "--quiet", "--short", "HEAD") || head
      streaks = previous["failed_rounds_by_branch"].is_a?(Hash) ? previous["failed_rounds_by_branch"] : {}
      rounds = report.failed? ? streaks[branch].to_i + 1 : 0
      branches = Git.run(@root, "for-each-ref", "--format=%(refname:short)%0a%(refname:lstrip=2)", "refs/heads", complete: true).lines.map(&:chomp)
      streaks = streaks.select { |name, count| count.is_a?(Integer) && count.positive? && branches.include?(name) }
      streaks = streaks.except(branch.to_s).merge(rounds.positive? ? {branch.to_s => rounds} : {})
      record = {
        "version" => 1,
        "harness" => VERSION,
        "passed" => !report.failed?,
        "fingerprint" => fingerprint,
        "base_branch" => base_branch,
        "base_resolved" => changes.base_found?,
        "on_base" => on_base?(changes),
        "merge_base" => changes.merge_base,
        "branch" => branch,
        "head" => head,
        "verified_at" => Time.now.utc.iso8601,
        "failed_rounds" => rounds,
        "failed_rounds_by_branch" => streaks,
        "files" => report.files.size,
        "checks" => report.results.map { |result| {"name" => result.name, "status" => result.status.to_s, "summary" => result.summary} }
      }
      path = File.join(@root, PATH)
      FileUtils.mkdir_p(File.dirname(path))
      temporary = "#{path}.#{Process.pid}.tmp"
      File.write(temporary, JSON.pretty_generate(record) + "\n")
      File.rename(temporary, path)
      record
    end

    # Whether the last verify passed on exactly the current change, compared against the base
    # branch that verify used (`default_base` when there is no record).
    def status(default_base)
      record = self.class.load(@root)
      return Status.new(ok: false, message: "no verification evidence; run bin/agent-check verify") unless record
      unless record["passed"] == true
        failed = Array(record["checks"]).select { |check| check["status"] == "fail" }.map { |check| check["name"] }
        return Status.new(ok: false, message: "the last bin/agent-check verify failed (#{failed.join(", ")}); fix it and run it again")
      end
      if record["base_resolved"] == false || record["on_base"] == true
        return Status.new(ok: false, message: "the last bin/agent-check verify ran on #{record["base_branch"]} itself or without it, so it compared nothing; verify on a branch made from #{record["base_branch"]}")
      end

      base = record["base_branch"].is_a?(String) ? record["base_branch"] : default_base
      changes = ChangedFiles.new(@root, base_branch: base)
      unless changes.base_found?
        return Status.new(ok: false, message: "#{base} no longer resolves (#{changes.base_problem}), so the change can't be compared with what bin/agent-check verify checked")
      end
      if record["fingerprint"] != self.class.fingerprint(@root, changes)
        return Status.new(ok: false, message: "files changed after the last bin/agent-check verify; run it again")
      end

      Status.new(ok: true, message: "verified #{record["verified_at"]}")
    end

    # A one-line commit trailer describing the evidence, for `git commit --trailer`.
    def trailer(record)
      checks = Array(record["checks"]).group_by { |check| check["status"] }
      parts = %w[pass skip].filter_map do |status|
        names = Array(checks[status]).map { |check| check["name"] }
        "#{status}=#{names.join(",")}" if names.any?
      end
      "Verified-by: bin/agent-check verify #{record["harness"]} #{parts.join(" ")} fingerprint=#{record["fingerprint"].to_s[0, 12]}"
    end

    private

    # Whether the base ref is the branch checked out (e.g. verify on main against main).
    def on_base?(changes)
      ref = changes.base_ref
      return false unless ref

      current = Git.ask(@root, "symbolic-ref", "--quiet", "HEAD")
      !current.nil? && Git.run(@root, "rev-parse", "--symbolic-full-name", ref).strip == current
    end
  end
end
