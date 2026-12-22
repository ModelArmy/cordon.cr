require "random/secure"

module Cordon
  # One platform invocation of a sandboxed command: the argv that starts it,
  # the files the launcher reads, to delete once the command has exited, and
  # the environment and directory it starts in.
  #
  # *env*, when set, replaces the parent's environment entirely. *chdir*,
  # when set, is the directory the launcher starts in. When nil, each is
  # inherited from the parent, and the launcher is expected to set the
  # command's own, as bwrap's flags and wxc-exec.exe's config do.
  record Launch, argv : Array(String), files : Array(String) = [] of String,
    env : Hash(String, String)? = nil, chdir : String? = nil do
    # Deletes #files, skipping any already gone.
    def delete_files : Nil
      files.each { |path| File.delete?(path) }
    end
  end

  # Abstract base for platform-specific sandbox runners.
  # Concrete subclasses translate a Policy into a native invocation.
  abstract class Runner
    # Exit code of a run whose Cancellation was cancelled before it started.
    NOT_STARTED_EXIT_CODE = 130

    # Exit code reported for a killed command whose own status can't be
    # collected: 128 + SIGKILL.
    KILLED_EXIT_CODE = 137

    # How long #run waits, after killing a command, for its output to close.
    OUTPUT_GRACE = 2.seconds

    # Returns true if the underlying sandbox binary is present and usable.
    abstract def available? : Bool

    # Runs *command* inside the sandbox described by *policy*.
    #
    # If *shell* is true, *command* must be a single-element array holding
    # a full shell script string, executed via `/bin/sh -c`. No
    # positional-arg forwarding is supported — build the complete script
    # string yourself before calling. /bin/sh must be exec-granted by
    # *policy* (e.g. via Preset::System), same as any other target;
    # shell: true is not an implicit exec exception.
    #
    # If *shell* is false (the default), *command* is the literal argv —
    # command[0] is exec'd directly with command[1..] as its arguments, no
    # shell involved.
    #
    # *timeout* and *cancel* end a command that doesn't finish. Once
    # *timeout* has passed, or *cancel* is cancelled, the command is killed
    # without a grace period and the call returns the output written so far,
    # with Result#timed_out? or Result#cancelled? set. Both also end a wait
    # for output that stays open after the command exited, which only a
    # process the command started can cause. A *cancel* that is already
    # cancelled starts nothing. A non-positive *timeout* raises
    # ArgumentError.
    #
    #   token = Cordon::Cancellation.new
    #   result = runner.run(["make"], policy, timeout: 10.minutes, cancel: token)
    #
    # The kill also ends the processes the command started. On macOS, one that
    # left the command's process group (with setsid, as daemons do) survives;
    # if it keeps the command's output open, the call gives up on it
    # OUTPUT_GRACE after the kill and sets Result#descendants_remain?.
    #
    # On macOS, a command given *timeout* or *cancel* no longer receives the
    # terminal's Ctrl-C, being in a process group of its own. A program that
    # Ctrl-C ends would leave the command running: pass *cancel* and cancel
    # it from Process.on_terminate.
    def run(command : Array(String), policy : Policy, shell : Bool = false, *,
            timeout : Time::Span? = nil, cancel : Cancellation? = nil) : Result
      if timeout && timeout <= Time::Span.zero
        raise ArgumentError.new("timeout must be positive, got #{timeout}")
      end
      return Result.new(NOT_STARTED_EXIT_CODE, "", "", cancelled: true) if cancel.try(&.cancelled?)

      invocation = launch(command, policy, shell)
      begin
        execute(invocation, timeout, cancel)
      ensure
        invocation.delete_files
      end
    end

    # Starts *command* inside the sandbox described by *policy*, yields the
    # running process and returns the block's value. For a command that
    # talks to its caller while it runs, such as a language server or a
    # worker driven over stdin and stdout.
    #
    #   Cordon.runner.spawn(["cat"], policy, input: :pipe, output: :pipe) do |process|
    #     process.input.puts "hello"
    #     process.input.close
    #     process.output.gets # => "hello"
    #   end
    #
    # *input*, *output* and *error* go to Process.new unchanged. See #run for
    # *shell*. Raises before starting anything, as #run does, when the
    # runner is unavailable or the policy can't be expressed.
    #
    # However the block ends (returning, raising, or leaving with break or
    # return), the process is killed if still running and waited for, and
    # the launcher's files are deleted. An exception from the block is then
    # re-raised. Killing the yielded process ends the sandboxed command on
    # every platform.
    #
    # Processes the command started end with it on Linux and Windows. On
    # macOS they outlive it unless *kill_descendants* is true, which puts the
    # command in a process group of its own. SpawnedProcess#terminate and the
    # clean-up after the block then reach the whole group, except a process
    # that left it with setsid. The command no longer receives the terminal's
    # Ctrl-C, and is stopped if it reads from the terminal: use it with
    # *input* closed or piped, and handle interrupts in the caller.
    def spawn(command : Array(String), policy : Policy, *, shell : Bool = false,
              input : Process::Stdio = Process::Redirect::Close,
              output : Process::Stdio = Process::Redirect::Close,
              error : Process::Stdio = Process::Redirect::Close,
              kill_descendants : Bool = false, & : SpawnedProcess -> T) : T forall T
      invocation = launch(command, policy, shell)
      own_group = kill_descendants && leaves_descendants?
      process = start_spawned(invocation, input, output, error, own_group)
      # Read by the ensure clause when the block leaves with break or return.
      finished = false # ameba:disable Lint/UselessAssign
      begin
        # The block's value is wrapped in a Tuple so that a block returning an
        # Exception isn't mistaken for one that raised.
        outcome = begin
          {yield(process)}
        rescue ex
          ex
        end
        finished = true
        stop_error = clean_up_spawned(process, invocation)
        raise outcome if outcome.is_a?(Exception)
        raise stop_error if stop_error
        outcome[0]
      ensure
        unless finished
          stop_error = clean_up_spawned(process, invocation)
          raise stop_error if stop_error
        end
      end
    end

    # Returns the platform invocation that runs *command* under *policy*,
    # creating any files it needs (see Launch). Raises
    # RunnerUnavailableError when the runner is unavailable, PolicyError
    # for a policy the platform can't express, and ArgumentError for a
    # *command* that breaks *shell*'s contract (see #run).
    protected abstract def launch(command : Array(String), policy : Policy, shell : Bool) : Launch

    # Whether processes a command started outlive it when it is killed, so
    # that ending them takes a process group.
    protected def leaves_descendants? : Bool
      false
    end

    # Replaces the current process with *command*, inside the sandbox
    # described by *policy*. Used for self-relaunch (Cordon.relaunch) —
    # the caller does not resume; either the sandboxed command takes over
    # the process image, or this raises.
    abstract def exec(command : Array(String), policy : Policy) : NoReturn

    # Launches *invocation* as a subprocess, capturing stdout and stderr.
    # stdin is closed. *timeout* and *cancel* are as for #run.
    #
    # Exit code follows Unix convention:
    #   - Normal exit: the process's own exit code.
    #   - Signal exit: 128 + signal number (e.g. SIGKILL → 137).
    #     sandbox-exec delivers a signal when a policy violation occurs at
    #     the process level (e.g. a required dylib cannot be loaded), so
    #     callers should treat exit codes ≥ 128 as likely sandbox violations.
    protected def execute(invocation : Launch, timeout : Time::Span? = nil, cancel : Cancellation? = nil) : Result
      stdout = IO::Memory.new
      stderr = IO::Memory.new
      own_group = leaves_descendants? && !(timeout.nil? && cancel.nil?)

      process = start_process(own_group) do
        SpawnedProcess.new(
          invocation.argv[0],
          invocation.argv[1..],
          env: invocation.env,
          clear_env: !invocation.env.nil?,
          chdir: invocation.chdir,
          output: stdout,
          error: stderr
        )
      end

      begin
        collect(process, stdout, stderr, timeout, cancel)
      ensure
        process.close
      end
    end

    # Waits for *process*, which writes to *stdout* and *stderr*, and builds
    # the Result. Process#wait returns once the process has exited and its
    # output has closed, so it runs in a fiber that the timer and the token
    # can overrule.
    private def collect(process : SpawnedProcess, stdout : IO::Memory, stderr : IO::Memory,
                        timeout : Time::Span?, cancel : Cancellation?) : Result
      exited = Channel(Process::Status | Exception).new(1)
      ::spawn do
        exited.send(process.wait)
      rescue ex
        exited.send(ex)
      end

      outcome = await_exit(exited, timeout, cancel)
      case outcome
      in Process::Status
        Result.new(exit_code_of(outcome), stdout.to_s, stderr.to_s)
      in Exception
        raise outcome
      in Symbol
        interrupted(process, exited, outcome, stdout, stderr)
      end
    end

    # Kills *process* after *cause* (:timed_out or :cancelled) and returns
    # what it wrote. If the output still hasn't closed OUTPUT_GRACE later,
    # something the process started holds it open: the wait is abandoned
    # and the output so far returned.
    private def interrupted(process : SpawnedProcess, exited : Channel(Process::Status | Exception), cause : Symbol,
                            stdout : IO::Memory, stderr : IO::Memory) : Result
      kill_running(process)
      outcome = await_exit(exited, OUTPUT_GRACE, nil)
      case outcome
      in Process::Status
        Result.new(exit_code_of(outcome), stdout.to_s, stderr.to_s,
          timed_out: cause == :timed_out, cancelled: cause == :cancelled)
      in Exception
        raise outcome
      in Symbol
        Result.new(KILLED_EXIT_CODE, stdout.to_s, stderr.to_s,
          timed_out: cause == :timed_out, cancelled: cause == :cancelled, descendants_remain: true)
      end
    end

    # Returns what arrives first on *exited*, or :timed_out once *limit* has
    # passed, or :cancelled once *cancel* is cancelled.
    private def await_exit(exited : Channel(Process::Status | Exception), limit : Time::Span?,
                           cancel : Cancellation?) : Process::Status | Exception | Symbol
      signal = cancel.try(&.signal) || Channel(Nil).new
      if limit
        select
        when result = exited.receive
          result
        when timeout(limit)
          :timed_out
        when signal.receive?
          :cancelled
        end
      else
        select
        when result = exited.receive
          result
        when signal.receive?
          :cancelled
        end
      end
    end

    # Kills *process* without a grace period unless it has exited, and its
    # group, if it leads one, in either case.
    private def kill_running(process : SpawnedProcess) : Nil
      return if process.terminated? && !process.leads_group?

      process.terminate(graceful: false)
    rescue RuntimeError
      # The process exited between the check and the signal.
    end

    # Returns *status*'s exit code, or the code for an abnormal exit.
    private def exit_code_of(status : Process::Status) : Int32
      status.normal_exit? ? status.exit_code : abnormal_exit_code(status)
    end

    # Returns the process the block starts, leading a process group of its
    # own if *own_group*.
    private def start_process(own_group : Bool, & : -> SpawnedProcess) : SpawnedProcess
      return yield unless own_group

      process = ProcessGroup.start_in_own { yield }
      process.leads_group = true
      process
    end

    # Starts *invocation*'s argv, deleting its files if the start fails.
    private def start_spawned(invocation : Launch, input : Process::Stdio, output : Process::Stdio,
                              error : Process::Stdio, own_group : Bool) : SpawnedProcess
      start_process(own_group) do
        SpawnedProcess.new(invocation.argv[0], invocation.argv[1..],
          env: invocation.env, clear_env: !invocation.env.nil?, chdir: invocation.chdir,
          input: input, output: output, error: error)
      end
    rescue ex
      invocation.delete_files
      raise ex
    end

    # Kills *process* unless it has exited, waits for it and deletes
    # *invocation*'s files. Returns the error raised while stopping the
    # process, if any.
    #
    # #spawn calls this as ordinary code after rescuing the block's
    # exception, never from an ensure clause while that exception is in
    # flight: on Windows, waiting there can end the program with a
    # fail-fast (0xC0000409).
    private def clean_up_spawned(process : SpawnedProcess, invocation : Launch) : Exception?
      stop_spawned(process)
      nil
    rescue ex
      ex
    ensure
      invocation.delete_files
    end

    # Kills *process* and its group (see #kill_running), then waits for it.
    # The block was the place for a graceful shutdown. A process that was
    # waited for is left alone unless it led a group: on Windows it can no
    # longer be queried.
    private def stop_spawned(process : SpawnedProcess) : Nil
      kill_running(process) if process.leads_group? || !process.waited?
      process.wait
    end

    # Returns the exit code for an abnormal exit, where status.exit_code
    # raises: 128 + signal number on Unix, as shells report it; on Windows the
    # raw NTSTATUS as a signed value (0xC0000142 → -1073741502), as
    # PowerShell's $LASTEXITCODE reports it.
    private def abnormal_exit_code(status : Process::Status) : Int32
      {% if flag?(:win32) %}
        status.system_exit_status.to_i32!
      {% else %}
        128 + (status.exit_signal?.try(&.value) || 128)
      {% end %}
    end

    # Replaces the current process image with *argv*, inside the sandbox.
    # Unlike #execute, this does not spawn a child — the calling process
    # itself becomes the sandboxed process. Used by Cordon.relaunch for
    # self-relaunch (see cordon.cr). Only returns if execve(2) fails.
    #
    # *env* and *chdir*, when set, replace the current environment and
    # directory, as Launch#env and Launch#chdir do.
    protected def replace_process(argv : Array(String), env : Hash(String, String)? = nil,
                                  chdir : String? = nil) : NoReturn
      Process.exec(argv[0], argv[1..], env: env, clear_env: !env.nil?, chdir: chdir)
    end

    # Short platform-facing name for this runner (e.g. "bwrap",
    # "sandbox-exec"), used in ConfirmReport output.
    abstract def name : String

    # Confirms that this runner does not merely exist (see #available?)
    # but actually enforces isolation on the current host.
    #
    # #available? only checks that the sandbox binary is on PATH — it
    # can't see kernel restrictions (e.g. unprivileged user namespaces
    # disabled), a restrictive AppArmor/SELinux profile, or a container
    # missing the right capabilities. Some of these failure modes are
    # silent: the tool runs and exits 0 without actually confining
    # anything, which #available? has no way to detect at all.
    #
    # Runs a handful of real, spawned probes — using #run, so they go
    # through the real platform-native invocation, the same path #run
    # itself takes — and reports pass/fail for each with captured
    # stdout/stderr for diagnosis. This spawns several subprocesses, so
    # call it explicitly (e.g. from `cordon confirm`), not as part of
    # every #run.
    def confirm : ConfirmReport
      unless available?
        return ConfirmReport.new(name, [
          ProbeResult.new(
            "availability", "#{name} found on PATH",
            false, false, nil, "", "#{name} not found in PATH.", nil
          ),
        ], unavailable_hint)
      end

      probes = [] of ProbeResult

      if system_policy = confirm_system_policy
        isolation_probe, grant_probe = confirm_isolation_and_grant_probes(system_policy)
        probes << isolation_probe
        probes << grant_probe
        probes << confirm_network_probe(system_policy)
      else
        probes << ProbeResult.skip(
          "isolation", "denies reading a file outside the policy",
          "Preset::System has no static preset for this platform; " \
          "cannot exec probe commands to test isolation."
        )
        probes << ProbeResult.skip(
          "grant", "allows reading a file inside a granted path",
          "Preset::System has no static preset for this platform."
        )
        probes << ProbeResult.skip(
          "network", "denies outbound network access by default",
          "Preset::System has no static preset for this platform."
        )
      end

      failing = probes.reject(&.skipped?).reject(&.passed?)
      ConfirmReport.new(name, probes, failing.empty? ? nil : failure_hint)
    end

    # Hint shown when the sandbox binary isn't found at all. Overridden
    # per-runner with the platform-appropriate install/availability note.
    protected def unavailable_hint : String
      "#{name} was not found on PATH."
    end

    # Hint shown when at least one probe ran and failed. Overridden
    # per-runner with platform-specific troubleshooting steps for the
    # most common causes of silent enforcement failure.
    protected def failure_hint : String?
      nil
    end

    # Returns the System preset for the current platform, or nil if this
    # platform has none. Confirm's probes need *some* exec grant to run
    # `cat` (or cmd.exe on Windows) at all — without it, "denied" would just mean "couldn't exec
    # cat", not "the target was correctly outside the policy" — so the
    # probes are skipped rather than run against a meaningless policy.
    private def confirm_system_policy : Policy?
      Preset::System.for_current_platform
    rescue UnsupportedPlatformError
      nil
    end

    private def confirm_isolation_and_grant_probes(system_policy : Policy) : {ProbeResult, ProbeResult}
      tmp_root = begin
        File.realpath(Dir.tempdir)
      rescue File::Error
        Dir.tempdir
      end

      probe_dir = File.join(tmp_root, "cordon_confirm_#{Random::Secure.hex(4)}")
      Dir.mkdir_p(probe_dir)
      target = File.join(probe_dir, "canary.txt")
      File.write(target, "cordon-confirm-canary")

      begin
        # Isolation: system_policy alone grants no read access to
        # probe_dir, so the reader can be exec'd but must not be able to
        # read the target — a real denial, not a missing-tool false positive.
        deny_result = run(confirm_read_command(target), system_policy)
        isolation = ProbeResult.from_result(
          "isolation", "denies reading a file outside the policy",
          deny_result, expect_success: false
        )

        # Grant: same target, now explicitly granted read-only, proving
        # the runner isn't just failing closed on everything.
        grant_policy = Policy.build(&.read_only(probe_dir)).merge(system_policy)
        allow_result = run(confirm_read_command(target), grant_policy)
        passed = allow_result.success? && allow_result.stdout.includes?("cordon-confirm-canary")
        grant = ProbeResult.new(
          "grant", "allows reading a file inside a granted path",
          passed, false, nil, allow_result.stdout, allow_result.stderr, allow_result.exit_code
        )

        {isolation, grant}
      ensure
        File.delete(target) if File.exists?(target)
        Dir.delete(probe_dir) if Dir.exists?(probe_dir)
      end
    end

    # Command that prints the file at *path*: cat, or cmd.exe's type on
    # Windows, which has no cat.
    private def confirm_read_command(path : String) : Array(String)
      {% if flag?(:win32) %}
        ["cmd.exe", "/d", "/c", "type", path]
      {% else %}
        ["cat", path]
      {% end %}
    end

    # TEST-NET-1 (RFC 5737): reserved for documentation, never routed on
    # the public internet. A short --connect-timeout keeps this fast
    # rather than hanging if this ever runs unsandboxed.
    CONFIRM_NETWORK_TEST_ADDR = "192.0.2.1"

    private def confirm_network_probe(system_policy : Policy) : ProbeResult
      cmd = confirm_network_command
      return ProbeResult.skip(
        "network", "denies outbound network access by default",
        "None of nc, curl, or wget were found on PATH to probe with."
      ) unless cmd

      # A raw TCP connect, not a DNS/lookup helper — a name lookup can be
      # satisfied by a system resolver daemon (nscd, mDNSResponder)
      # reachable outside the sandbox's own network grant, which would
      # let this probe "pass" without the sandboxed process's actual
      # network access ever being exercised.
      result = run(cmd, system_policy)
      ProbeResult.from_result(
        "network", "denies outbound network access by default",
        result, expect_success: false
      )
    end

    # First of nc / curl / wget found on PATH, each invoked to attempt a
    # raw connection to CONFIRM_NETWORK_TEST_ADDR:80 with a short timeout.
    # Falls back through the list since not every environment ships nc —
    # curl and wget are the next most commonly preinstalled alternatives.
    #
    # On Windows, curl.exe ships with the OS (Windows 10 and later).
    private def confirm_network_command : Array(String)?
      {% if flag?(:win32) %}
        return ["curl.exe", "--connect-timeout", "2", "-s", "-o", "NUL",
                "http://#{CONFIRM_NETWORK_TEST_ADDR}/"]
      {% end %}

      if Process.find_executable("nc")
        ["nc", "-w", "2", CONFIRM_NETWORK_TEST_ADDR, "80"]
      elsif Process.find_executable("curl")
        ["curl", "--connect-timeout", "2", "-s", "-o", "/dev/null",
         "http://#{CONFIRM_NETWORK_TEST_ADDR}/"]
      elsif Process.find_executable("wget")
        ["wget", "--timeout=2", "-q", "-O", "/dev/null",
         "http://#{CONFIRM_NETWORK_TEST_ADDR}/"]
      end
    end

    # Note: `covers?` (boundary-safe subpath check) and `locate_command`
    # (PATH lookup for bare command names) used to live here, shared by
    # both runners so each could grant the target command's own binary an
    # implicit exec exception. That exception is gone — the policy alone
    # defines what may be exec'd — so neither helper has a caller. They
    # were removed rather than left dangling; recover them from git
    # history if a future runner needs the same primitives.
  end
end
