# frozen_string_literal: true

require "rails_agent_harness/processes"

RSpec.describe RailsAgentHarness::Processes do
  after { described_class.isolate = false }

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  def eventually(seconds = 5)
    limit = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until yield
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > limit

      Thread.pass
    end
    true
  end

  it "captures stdout, stderr and the status, apart or together" do
    script = 'STDOUT.print "out"; STDOUT.flush; STDERR.print "err"; exit 3'

    stdout, stderr, status = described_class.capture("ruby", "-e", script, chdir: Dir.pwd)
    expect([stdout, stderr, status.exitstatus]).to eq(["out", "err", 3])

    output, status = described_class.capture_merged("ruby", "-e", script, chdir: Dir.pwd)
    expect([output, status.exitstatus]).to eq(["outerr", 3])
  end

  it "does not hand its stdin to the subprocess" do
    stdout, = described_class.capture("ruby", "-e", "print STDIN.read.inspect", chdir: Dir.pwd)

    expect(stdout).to eq('""')
  end

  it "stops a running subprocess and what it started, also when they ignore SIGTERM" do
    Dir.mktmpdir do |dir|
      child = <<~RUBY
        trap("TERM") {}
        grandchild = spawn("ruby", "-e", 'trap("TERM") {}; sleep 60')
        File.write(#{File.join(dir, "pids").dump}, "\#{Process.pid} \#{grandchild}")
        STDOUT.puts "started"
        STDOUT.flush
        sleep 60
      RUBY
      described_class.isolate = true
      status = nil
      worker = Thread.new { _, status = described_class.capture_merged("ruby", "-e", child, chdir: dir) }
      expect(eventually { File.exist?(File.join(dir, "pids")) && !File.empty?(File.join(dir, "pids")) }).to be(true)
      pids = File.read(File.join(dir, "pids")).split.map(&:to_i)

      described_class.terminate(grace: 0.2)
      worker.join(5)

      expect(status).to be_signaled
      expect(eventually { pids.none? { |pid| alive?(pid) } }).to be(true), "the subprocess or its child outlived terminate"
    end
  end

  it "starts nothing after terminate, until the next hook" do
    described_class.isolate = true
    described_class.terminate

    expect { described_class.capture("ruby", "-e", "print 1", chdir: Dir.pwd) }.to raise_error(RailsAgentHarness::Error, /ran out of time/)
    expect { described_class.capture_merged("ruby", "-e", "print 1", chdir: Dir.pwd) }.to raise_error(RailsAgentHarness::Error, /ran out of time/)

    described_class.isolate = false
    expect(described_class.capture("ruby", "-e", "print 1", chdir: Dir.pwd).first).to eq("1")
  end

  it "stops a subprocess that registers after terminate took its list" do
    described_class.isolate = true
    described_class.instance_variable_set(:@terminated, true)

    _, status = described_class.capture_merged("ruby", "-e", "sleep 60", chdir: Dir.pwd)
    expect(status).to be_signaled
  end

  it "closes without waiting for a subprocess that is being started" do
    described_class.isolate = true
    lock = described_class.instance_variable_get(:@lock)
    closed = lock.synchronize { Thread.new { described_class.close }.join(2) }

    expect(closed).not_to be_nil
    expect { described_class.capture("ruby", "-e", "1", chdir: Dir.pwd) }.to raise_error(RailsAgentHarness::Error, /ran out of time/)
  end

  it "reports a command that can't be started and keeps working" do
    expect { described_class.capture("no-such-command-here", chdir: Dir.pwd) }.to raise_error(Errno::ENOENT)
    expect(described_class.capture_merged("ruby", "-e", "print 1", chdir: Dir.pwd).first).to eq("1")
  end

  it "leaves subprocesses in the caller's process group outside hooks, and does nothing when none run" do
    stdout, = described_class.capture("ruby", "-e", "print Process.getpgrp", chdir: Dir.pwd)
    expect(stdout.to_i).to eq(Process.getpgrp)

    described_class.isolate = true
    stdout, = described_class.capture("ruby", "-e", "print Process.getpgrp == Process.pid", chdir: Dir.pwd)
    expect(stdout).to eq("true")
    expect { described_class.terminate }.not_to raise_error
  end
end
