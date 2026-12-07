# frozen_string_literal: true

require "rails_agent_harness"
require "rails_agent_harness/git"

module RailsAgentHarness
  # Files that differ from the merge base with the base branch: committed on this branch,
  # staged, unstaged and untracked. Paths are root-relative, and only files under the root
  # count (the app can be a subdirectory of a larger repository).
  class ChangedFiles
    # `git hash-object -t tree /dev/null`: diffing against it lists every file in a repo
    # that has no commits yet.
    EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

    def initialize(root, base_branch:)
      @root = root.to_s
      @base_branch = base_branch
      Git.repository!(@root)
    end

    # Existing files that were added, copied, modified or renamed since the merge base,
    # plus untracked files (respecting .gitignore).
    def list
      @list ||= existing(diff_paths("--diff-filter=ACMR") + untracked)
    end

    # Files newly added since the merge base, plus untracked files.
    def added
      @added ||= existing(diff_paths("--diff-filter=A") + untracked)
    end

    # Every path that differs from the merge base (added, copied, modified, renamed or changed
    # type) or is untracked, without filtering out symlinks or missing targets.
    def all_paths
      @all_paths ||= (diff_paths("--diff-filter=ACMRT") + untracked).uniq.sort
    end

    # Tracked files deleted since the merge base (renamed files count under their old name).
    def deleted
      @deleted ||= diff_paths("--no-renames", "--diff-filter=D").uniq.sort
    end

    # Every line of the file as [line number, text] pairs; none when it isn't a file.
    def self.numbered_lines(full_path)
      return [] unless File.file?(full_path)

      RailsAgentHarness.utf8(File.binread(full_path)).lines.map.with_index(1) { |line, number| [number, line.chomp] }
    end

    # The lines of `path` added since the merge base, as [line number, text] pairs. Every line
    # of an untracked file counts as added.
    def added_lines(path)
      full_path = File.join(@root, path)
      return [] unless File.file?(full_path)
      return self.class.numbered_lines(full_path) if untracked.include?(path)

      number = 0
      Git.run(@root, "diff", "--relative", "--no-color", "--no-ext-diff", "-U0", merge_base, "--", path).lines.filter_map do |line|
        if (hunk = line[/\A@@ -\S+ \+(\d+)/, 1])
          number = hunk.to_i
          nil
        elsif line.start_with?("+") && !line.start_with?("+++")
          number += 1
          [number - 1, line.delete_prefix("+").chomp]
        end
      end
    end

    # The base branch ref that resolved (`main` or `origin/main`), or nil.
    def base_ref
      base.first
    end

    # The merge base with the base branch (`<base>`, then `origin/<base>`). When neither exists,
    # or neither shares history with HEAD, the HEAD commit; the empty tree before the first
    # commit. A git failure is never taken for a missing branch: it raises.
    def merge_base
      @merge_base ||= base.last || head || EMPTY_TREE
    end

    # Whether the base branch (or origin/<base>) resolved, i.e. #merge_base didn't fall back.
    def base_found?
      !base.last.nil?
    end

    # Why #merge_base fell back, or nil when the base branch resolved.
    def base_problem
      return if base_found?
      return "this repository has no commits yet" unless head

      @base_problem ||= begin
        names = [@base_branch, "origin/#{@base_branch}"]
        present = names.select { |name| Git.commit(@root, name) }
        if present.empty?
          "neither #{names.join(" nor ")} exists"
        else
          "#{present.join(" and ")} #{(present.size == 1) ? "shares" : "share"} no history with HEAD"
        end
      end
    end

    private

    # [ref, merge base] of the first of `<base>` and `origin/<base>` that exists and shares
    # history with HEAD; [nil, nil] when there is none.
    def base
      @base ||= begin
        found = head && [@base_branch, "origin/#{@base_branch}"].lazy.filter_map do |name|
          next unless Git.commit(@root, name)

          sha = Git.ask(@root, "merge-base", "HEAD", name)
          [name, sha] if sha && !sha.empty?
        end.first
        found || [nil, nil]
      end
    end

    # The HEAD commit, or nil before the first commit.
    def head
      return @head if defined?(@head)

      @head = Git.commit(@root, "HEAD")
    end

    def untracked
      @untracked ||= git_paths("ls-files", "--others", "--exclude-standard", "-z")
    end

    def existing(paths)
      paths.uniq.select { |path| File.file?(File.join(@root, path)) }.sort
    end

    # Paths that differ from the merge base, as `git diff --name-only` filtered by `filter`.
    def diff_paths(*filter)
      git_paths("diff", "--relative", "--name-only", "-z", *filter, merge_base)
    end

    def git_paths(*args)
      Git.run(@root, *args).split("\0")
    end
  end
end
