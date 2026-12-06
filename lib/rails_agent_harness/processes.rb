# frozen_string_literal: true

require "open3"
require "rails_agent_harness"

module RailsAgentHarness
  # Every subprocess the harness starts goes through here, so a hook that runs out of time can
  # stop what it started instead of leaving it behind.
  module Processes
    @running = {}
    @lock = Mutex.new
    @isolate = false
    @stopped = false
    @terminated = false

    class << self
      # While a hook runs under a deadline its subprocesses get their own process group, so
      # #terminate also reaches what they started. Outside hooks they stay in the terminal's
      # group and Ctrl-C reaches them as usual. Setting it also lifts an earlier #terminate.
      def isolate=(value)
        @lock.synchronize do
          @isolate = value
          @stopped = false
          @terminated = false
        end
      end

      # [stdout, stderr, status] of `command` (an argv array) run in `chdir`.
      def capture(*command, chdir:)
        stdin, stdout, stderr, thread = start { Open3.popen3(*command, chdir: chdir, pgroup: @isolate ? true : nil) }
        stdin.close
        readers = [stdout, stderr].map do |io|
          Thread.new { io.read }.tap { |reader| reader.report_on_exception = false }
        end
        [*readers.map(&:value), thread.value]
      ensure
        finish(thread, stdin, stdout, stderr)
      end

      # [stdout and stderr together, status] of `command` run in `chdir`.
      def capture_merged(*command, chdir:)
        stdin, output, thread = start { Open3.popen2e(*command, chdir: chdir, pgroup: @isolate ? true : nil) }
        stdin.close
        [output.read, thread.value]
      ensure
        finish(thread, stdin, output)
      end

      # Refuses to start new subprocesses from now on, without waiting for anything: one that
      # is being started at this moment registers itself and is then stopped by #terminate, or
      # by its own starter when #terminate has already run.
      def close
        @stopped = true
      end

      # Stops every subprocess still running (SIGTERM, then SIGKILL for what ignores it after
      # `grace` seconds) and refuses to start new ones, so work that was abandoned can't start
      # one behind its back.
      def terminate(grace: 0.5)
        @stopped = true
        targets = @lock.synchronize do
          @terminated = true
          @running.dup
        end
        return if targets.empty?

        signal(targets, "TERM")
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + grace
        sleep 0.02 while @lock.synchronize { @running.any? } && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        signal(targets, "KILL")
      end

      private

      # Starts a subprocess and registers it. The thread can't be killed between the two, so
      # no subprocess exists that #terminate doesn't know about; one registered after
      # #terminate took its list is stopped here.
      def start
        Thread.handle_interrupt(Object => :never) do
          raise Error, "the hook ran out of time; no more commands are started" if @stopped

          yield.tap do |*, thread|
            late = @lock.synchronize do
              @running[thread.pid] = @isolate
              @terminated
            end
            signal({thread.pid => @isolate}, "KILL") if late
          end
        end
      end

      def finish(thread, *streams)
        streams.compact.each { |io| io.close unless io.closed? }
        return unless thread

        thread.join
        @lock.synchronize { @running.delete(thread.pid) }
      end

      def signal(targets, name)
        targets.each do |pid, group|
          Process.kill(name, group ? -pid : pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
      end
    end
  end
end
