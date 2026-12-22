require "../spec_helper"

# Runs its argv unsandboxed and records a launcher file per launch, so
# Runner#spawn's lifecycle can be tested on any host.
private class LocalRunner < Cordon::Runner
  getter files = [] of String

  def initialize(@argv : Array(String), @leaves_descendants : Bool = false)
  end

  # True makes *kill_descendants* use a process group, as SandboxExec does.
  protected def leaves_descendants? : Bool
    @leaves_descendants
  end

  def available? : Bool
    true
  end

  def name : String
    "local"
  end

  def exec(command : Array(String), policy : Cordon::Policy) : NoReturn
    raise "LocalRunner#exec is not used"
  end

  protected def launch(command : Array(String), policy : Cordon::Policy, shell : Bool) : Cordon::Launch
    file = File.tempfile("cordon_spawn_spec_", &.print("launcher file"))
    @files << file.path
    Cordon::Launch.new(@argv, [file.path])
  end
end

# A command that copies stdin to stdout and runs until stdin closes.
# sort.exe writes only at end of input; cat writes each line as it arrives.
private def stdin_echo_command : Array(String)
  {% if flag?(:win32) %}
    ["sort.exe"]
  {% else %}
    ["cat"]
  {% end %}
end

# Returns everything *io* yields until end of file, or nil if that takes
# longer than *limit*.
private def read_to_end_within(io : IO, limit : Time::Span) : String?
  done = Channel(String).new(1)
  spawn do
    begin
      done.send(io.gets_to_end)
    rescue IO::Error
      done.send("")
    end
  end
  select
  when text = done.receive
    text
  when timeout(limit)
    nil
  end
end

private def files_gone?(runner : LocalRunner) : Bool
  runner.files.none? { |path| File.exists?(path) }
end

describe Cordon::Runner do
  describe "#spawn" do
    policy = Cordon::Policy.new

    it "returns the block's value" do
      runner = LocalRunner.new(stdin_echo_command)
      value = runner.spawn([] of String, policy, input: :pipe, output: :pipe) { 42 }
      value.should eq(42)
    end

    it "kills a process still running after the block, waits for it and deletes the launcher's files" do
      runner = LocalRunner.new(stdin_echo_command)
      process = runner.spawn([] of String, policy, input: :pipe, output: :pipe) { |spawned| spawned }

      process.waited?.should be_true
      files_gone?(runner).should be_true
    end

    it "re-raises the block's exception after cleaning up" do
      runner = LocalRunner.new(stdin_echo_command)
      yielded = nil

      expect_raises(Exception, "raised in the block") do
        runner.spawn([] of String, policy, input: :pipe, output: :pipe) do |process|
          yielded = process
          raise "raised in the block"
        end
      end

      yielded.try(&.waited?).should be_true
      files_gone?(runner).should be_true
    end

    it "cleans up when the block breaks out" do
      runner = LocalRunner.new(stdin_echo_command)
      process = runner.spawn([] of String, policy, input: :pipe, output: :pipe) { |spawned| break spawned }

      process.waited?.should be_true
      files_gone?(runner).should be_true
    end

    it "lets the block wait for the process itself" do
      runner = LocalRunner.new(stdin_echo_command)
      status = runner.spawn([] of String, policy, input: :pipe, output: :pipe) do |process|
        process.input.close
        process.wait.should be(process.wait)
        process.wait
      end

      status.success?.should be_true
      files_gone?(runner).should be_true
    end

    it "deletes the launcher's files and raises when the process can't start" do
      missing = File.join(Dir.tempdir, "cordon_missing_#{Random::Secure.hex(4)}")
      runner = LocalRunner.new([missing])

      expect_raises(File::Error) do
        runner.spawn([] of String, policy) { }
      end
      files_gone?(runner).should be_true
    end
  end
end

{% unless flag?(:win32) %}
  # Prints "ready" once its background child, which holds stdout, has started.
  private PARENT_OF_ONE = ["/bin/sh", "-c", "sleep 60 & echo ready; wait"]

  describe "Cordon::Runner#spawn with kill_descendants" do
    policy = Cordon::Policy.new

    it "ends the whole group when the yielded process is killed" do
      runner = LocalRunner.new(PARENT_OF_ONE, true)
      text = runner.spawn([] of String, policy, output: :pipe, kill_descendants: true) do |process|
        process.output.gets.should eq("ready")
        process.terminate(graceful: false)
        read_to_end_within(process.output, 5.seconds)
      end

      text.should_not be_nil, "the command's child outlived the kill"
    end

    it "asks the whole group to terminate" do
      runner = LocalRunner.new(PARENT_OF_ONE, true)
      status = runner.spawn([] of String, policy, output: :pipe, kill_descendants: true) do |process|
        process.output.gets.should eq("ready")
        process.terminate
        read_to_end_within(process.output, 5.seconds).should_not be_nil
        process.wait
      end

      status.exit_signal?.should eq(Signal::TERM)
    end

    it "ends the group after the block, also when the command has exited" do
      reader, writer = IO.pipe
      runner = LocalRunner.new(["/bin/sh", "-c", "sleep 60 & exit 0"], true)
      runner.spawn([] of String, policy, output: writer, kill_descendants: true) do |process|
        process.wait.success?.should be_true
      end
      writer.close

      read_to_end_within(reader, 5.seconds).should_not be_nil, "the command's child outlived the block"
    end

    it "leaves the command in the caller's group by default" do
      runner = LocalRunner.new(stdin_echo_command, true)
      runner.spawn([] of String, policy, input: :pipe, output: :pipe) do |process|
        Process.pgid(process.pid).should eq(Process.pgid)
      end
    end
  end
{% end %}

describe "Cordon.spawn in the platform sandbox" do
  pending_reason = "no sandbox runner is available on this host"

  {% unless flag?(:win32) %}
    it "ends the processes the command started, with kill_descendants" do
      pending!(pending_reason) unless Cordon.platform_runners.any?(&.available?)

      policy = Cordon::Preset::System.for_current_platform
      text = Cordon.spawn(PARENT_OF_ONE, policy, output: :pipe, error: :pipe, kill_descendants: true) do |process|
        process.output.gets.should eq("ready")
        process.terminate(graceful: false)
        read_to_end_within(process.output, 5.seconds)
      end

      text.should_not be_nil, "the command's child outlived the kill"
    end
  {% end %}

  it "passes stdin and stdout through to the sandboxed command" do
    pending!(pending_reason) unless Cordon.platform_runners.any?(&.available?)

    policy = Cordon::Preset::System.for_current_platform
    text = Cordon.spawn(stdin_echo_command, policy, input: :pipe, output: :pipe, error: :pipe) do |process|
      process.input.puts "hello from the cordon"
      process.input.close
      process.output.gets_to_end
    end

    text.strip.should eq("hello from the cordon")
  end

  it "ends the sandboxed command when the yielded process is killed" do
    pending!(pending_reason) unless Cordon.platform_runners.any?(&.available?)

    policy = Cordon::Preset::System.for_current_platform
    text = Cordon.spawn(stdin_echo_command, policy, input: :pipe, output: :pipe, error: :pipe) do |process|
      # Kill only once the command itself is running, not just its launcher.
      {% unless flag?(:win32) %}
        process.input.puts "ready"
        process.output.gets.should eq("ready")
      {% end %}
      process.terminate(graceful: false)
      read_to_end_within(process.output, 5.seconds)
    end

    text.should_not be_nil, "stdout stayed open after the yielded process was killed"
  end
end
