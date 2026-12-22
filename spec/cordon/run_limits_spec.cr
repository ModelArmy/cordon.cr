require "../spec_helper"

# Runs its argv unsandboxed and records a launcher file per launch, so
# Runner#run's timeout and cancellation can be tested on any host.
private class LimitsRunner < Cordon::Runner
  getter files = [] of String

  def initialize(@argv : Array(String))
  end

  def available? : Bool
    true
  end

  def name : String
    "limits"
  end

  def exec(command : Array(String), policy : Cordon::Policy) : NoReturn
    raise "LimitsRunner#exec is not used"
  end

  protected def launch(command : Array(String), policy : Cordon::Policy, shell : Bool) : Cordon::Launch
    file = File.tempfile("cordon_run_limits_spec_", &.print("launcher file"))
    @files << file.path
    Cordon::Launch.new(@argv, [file.path])
  end
end

# Prints "partial" and then runs for a minute without starting a process.
private def partial_then_wait_command : Array(String)
  {% if flag?(:win32) %}
    ["ping.exe", "-n", "60", "127.0.0.1"]
  {% else %}
    ["sh", "-c", "echo partial; exec sleep 60"]
  {% end %}
end

private def quick_command : Array(String)
  {% if flag?(:win32) %}
    ["cmd.exe", "/c", "echo done"]
  {% else %}
    ["sh", "-c", "echo done"]
  {% end %}
end

# Returns *result* with its output, for a failure message.
private def describe_result(result : Cordon::Result) : String
  "#{result}\nstdout: #{result.stdout}\nstderr: #{result.stderr}"
end

# Runs *runner*'s command and returns its result with the time it took.
private def timed_run(runner : Cordon::Runner, **options) : {Cordon::Result, Time::Span}
  result = nil
  elapsed = Time.measure { result = runner.run([] of String, Cordon::Policy.new, **options) }
  {result.not_nil!, elapsed}
end

describe Cordon::Cancellation do
  it "starts uncancelled and stays cancelled" do
    token = Cordon::Cancellation.new
    token.cancelled?.should be_false

    token.cancel
    token.cancel
    token.cancelled?.should be_true
  end
end

describe Cordon::Result do
  it "reports no interruption unless told" do
    result = Cordon::Result.new(0, "out", "err")

    result.timed_out?.should be_false
    result.cancelled?.should be_false
    result.descendants_remain?.should be_false
    result.to_s.should eq("#<Cordon::Result exit_code=0 stdout=3b stderr=3b>")
  end

  it "names the flags that are set" do
    result = Cordon::Result.new(137, "", "", timed_out: true, descendants_remain: true)

    result.timed_out?.should be_true
    result.cancelled?.should be_false
    result.descendants_remain?.should be_true
    result.to_s.should contain("timed_out descendants_remain")
  end
end

describe Cordon::Runner do
  describe "#run with a timeout or a cancellation token" do
    it "returns the output of a command that finishes in time" do
      runner = LimitsRunner.new(quick_command)
      result, _ = timed_run(runner, timeout: 30.seconds, cancel: Cordon::Cancellation.new)

      result.success?.should be_true
      result.stdout.strip.should eq("done")
      result.timed_out?.should be_false
      result.cancelled?.should be_false
      result.descendants_remain?.should be_false
    end

    it "kills a command that outlives its timeout" do
      runner = LimitsRunner.new(partial_then_wait_command)
      result, elapsed = timed_run(runner, timeout: 1.second)

      result.timed_out?.should be_true
      result.cancelled?.should be_false
      result.descendants_remain?.should be_false
      result.success?.should be_false
      elapsed.should be < 30.seconds
    end

    it "returns what the killed command had written" do
      pending!("needs a Windows command that prints before it waits") if {{ flag?(:win32) }}

      runner = LimitsRunner.new(partial_then_wait_command)
      result, _ = timed_run(runner, timeout: 1.second)

      result.stdout.strip.should eq("partial")
      result.exit_code.should eq(Cordon::Runner::KILLED_EXIT_CODE)
    end

    it "kills a command when the token is cancelled" do
      runner = LimitsRunner.new(partial_then_wait_command)
      token = Cordon::Cancellation.new
      spawn do
        sleep 300.milliseconds
        token.cancel
      end

      result, elapsed = timed_run(runner, cancel: token)

      result.cancelled?.should be_true
      result.timed_out?.should be_false
      result.descendants_remain?.should be_false
      elapsed.should be < 30.seconds
    end

    it "starts nothing when the token is already cancelled" do
      runner = LimitsRunner.new(quick_command)
      token = Cordon::Cancellation.new
      token.cancel

      result, _ = timed_run(runner, timeout: 30.seconds, cancel: token)

      result.cancelled?.should be_true
      result.exit_code.should eq(Cordon::Runner::NOT_STARTED_EXIT_CODE)
      result.stdout.should be_empty
      runner.files.should be_empty
    end

    it "deletes the launcher's files after a kill" do
      runner = LimitsRunner.new(partial_then_wait_command)
      timed_run(runner, timeout: 1.second)

      runner.files.size.should eq(1)
      runner.files.none? { |path| File.exists?(path) }.should be_true
    end

    it "rejects a timeout that is not positive" do
      runner = LimitsRunner.new(quick_command)

      expect_raises(ArgumentError, "timeout must be positive") do
        runner.run([] of String, Cordon::Policy.new, timeout: 0.seconds)
      end
      expect_raises(ArgumentError, "timeout must be positive") do
        runner.run([] of String, Cordon::Policy.new, timeout: -1.second)
      end
    end

    it "gives up on output that something the command started keeps open" do
      {% if flag?(:win32) %}
        pending!("a Windows command that leaves a process behind is not used here")
      {% else %}
        # The shell is killed; its background sleep survives and holds the pipes.
        runner = LimitsRunner.new(["sh", "-c", "sleep 30 & echo $!; wait"])
        result, elapsed = timed_run(runner, timeout: 1.second)

        begin
          result.timed_out?.should be_true
          result.descendants_remain?.should be_true
          result.exit_code.should eq(Cordon::Runner::KILLED_EXIT_CODE)
          elapsed.should be < 20.seconds
        ensure
          pid = result.stdout.strip.to_i?
          Process.signal(Signal::KILL, pid) if pid
        end
      {% end %}
    end
  end
end

describe "Cordon.run with a timeout in the platform sandbox" do
  pending_reason = "no sandbox runner is available on this host"

  it "kills a command that outlives it" do
    pending!(pending_reason) unless Cordon.platform_runners.any?(&.available?)

    policy = Cordon::Preset::System.for_current_platform
    result = nil
    elapsed = Time.measure { result = Cordon.run(sandboxed_wait_command, policy, timeout: 2.seconds) }
    result = result.not_nil!

    result.timed_out?.should be_true, describe_result(result)
    result.descendants_remain?.should be_false, describe_result(result)
    elapsed.should be < 30.seconds
  end

  it "stops when the token is cancelled" do
    pending!(pending_reason) unless Cordon.platform_runners.any?(&.available?)

    policy = Cordon::Preset::System.for_current_platform
    token = Cordon::Cancellation.new
    spawn do
      sleep 1.second
      token.cancel
    end

    result = Cordon.run(sandboxed_wait_command, policy, cancel: token)

    result.cancelled?.should be_true, describe_result(result)
  end
end
