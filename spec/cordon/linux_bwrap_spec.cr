require "../spec_helper"
require "file_utils"

# Whether this host has the NVIDIA device nodes allow_gpu binds.
private def nvidia_nodes_for_bwrap_spec? : Bool
  Cordon::Bwrap.gpu_device_nodes
  true
rescue Cordon::PolicyError
  false
end

# Yields a temporary directory holding an empty file for each of *names*,
# standing in for /dev.
private def with_fake_nvidia_dev_dir(names : Array(String), & : String ->) : Nil
  dir = File.tempname("cordon_dev")
  Dir.mkdir_p(dir)
  begin
    names.each { |name| File.write(File.join(dir, name), "") }
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe Cordon::Bwrap do
  runner = Cordon::Bwrap.new
  base_policy = Cordon::Policy.new

  describe ".gpu_device_nodes" do
    it "lists the per-GPU nodes in numeric order, then the shared nodes" do
      with_fake_nvidia_dev_dir(%w[nvidia0 nvidia10 nvidia2 nvidiactl nvidia-uvm nvidia-uvm-tools nvidia-modeset]) do |dir|
        Cordon::Bwrap.gpu_device_nodes(dir).should eq(%w[nvidia0 nvidia2 nvidia10 nvidiactl nvidia-uvm])
      end
    end

    it "names the shared nodes that are missing" do
      with_fake_nvidia_dev_dir(%w[nvidia0 nvidiactl]) do |dir|
        expect_raises(Cordon::PolicyError, /nvidia-uvm/) { Cordon::Bwrap.gpu_device_nodes(dir) }
      end
    end

    it "raises when there is no per-GPU node" do
      with_fake_nvidia_dev_dir(%w[nvidiactl nvidia-uvm]) do |dir|
        expect_raises(Cordon::PolicyError, /nvidia<N>/) { Cordon::Bwrap.gpu_device_nodes(dir) }
      end
    end

    it "raises when the directory does not exist" do
      expect_raises(Cordon::PolicyError, /allow_gpu/) { Cordon::Bwrap.gpu_device_nodes("/nonexistent/dev") }
    end
  end

  describe "#build_argv" do
    it "binds the NVIDIA device nodes with --dev-bind when allow_gpu is set" do
      with_fake_nvidia_dev_dir(%w[nvidia0 nvidiactl nvidia-uvm]) do |dir|
        argv = Cordon::Bwrap.new(dir).build_argv(["echo"], Cordon::Policy.build { |p| p.allow_gpu = true })
        binds = argv.each_cons(3).select { |trio| trio.first == "--dev-bind" }.to_a
        binds.should eq(%w[nvidia0 nvidiactl nvidia-uvm].map { |name| ["--dev-bind", File.join(dir, name), "/dev/#{name}"] })
        (argv.index!("--dev") < argv.index!("--dev-bind")).should be_true
      end
    end

    it "binds no device node by default" do
      with_fake_nvidia_dev_dir(%w[nvidia0 nvidiactl nvidia-uvm]) do |dir|
        Cordon::Bwrap.new(dir).build_argv(["echo"], base_policy).should_not contain("--dev-bind")
      end
    end

    it "raises PolicyError when allow_gpu is set and the nodes are missing" do
      with_fake_nvidia_dev_dir([] of String) do |dir|
        expect_raises(Cordon::PolicyError, /allow_gpu/) do
          Cordon::Bwrap.new(dir).build_argv(["echo"], Cordon::Policy.build { |p| p.allow_gpu = true })
        end
      end
    end

    it "starts with the bwrap binary" do
      runner.build_argv(["echo", "hi"], base_policy).first.should eq("bwrap")
    end

    it "clears environment and passes through defaults" do
      argv = runner.build_argv(["echo"], base_policy)
      argv.should contain("--clearenv")
    end

    it "mounts proc and dev" do
      argv = runner.build_argv(["echo"], base_policy)
      argv.should contain("--proc")
      argv.should contain("--dev")
    end

    it "always unshares PID namespace" do
      runner.build_argv(["echo"], base_policy).should contain("--unshare-pid")
    end

    it "kills the sandboxed command when its starter dies, by default" do
      runner.build_argv(["echo"], base_policy).should contain("--die-with-parent")
    end

    it "omits --die-with-parent when asked, as #exec does" do
      runner.build_argv(["echo"], base_policy, die_with_parent: false).should_not contain("--die-with-parent")
    end

    it "denies network by default" do
      runner.build_argv(["echo"], base_policy).should contain("--unshare-net")
    end

    it "allows network when policy says so" do
      policy = Cordon::Policy.build { |p| p.allow_network = true }
      argv = runner.build_argv(["echo"], policy)
      argv.should_not contain("--unshare-net")
      argv.should contain("--ro-bind-try")
    end

    it "binds read-only paths with --ro-bind" do
      policy = Cordon::Policy.build { |p| p.read_only "/usr/share" }
      argv = runner.build_argv(["echo"], policy)
      i = argv.index("--ro-bind")
      i.should_not be_nil
      argv[(i.not_nil! + 1)..(i.not_nil! + 2)].should eq(["/usr/share", "/usr/share"])
    end

    it "binds read-write paths with --bind" do
      policy = Cordon::Policy.build { |p| p.read_write "/tmp/work" }
      argv = runner.build_argv(["echo"], policy)
      i = argv.index("--bind")
      i.should_not be_nil
      argv[(i.not_nil! + 1)..(i.not_nil! + 2)].should eq(["/tmp/work", "/tmp/work"])
    end

    it "mounts tmpfs paths with --tmpfs" do
      policy = Cordon::Policy.build { |p| p.tmpfs "/tmp/scratch" }
      argv = runner.build_argv(["echo"], policy)
      i = argv.index("--tmpfs")
      i.should_not be_nil
      argv[i.not_nil! + 1].should eq("/tmp/scratch")
    end

    it "sets working directory with --chdir" do
      policy = Cordon::Policy.build { |p| p.working_dir = "/tmp/work" }
      argv = runner.build_argv(["echo"], policy)
      i = argv.index("--chdir")
      i.should_not be_nil
      argv[i.not_nil! + 1].should eq("/tmp/work")
    end

    it "adds --new-session when new_session is true" do
      runner.build_argv(["echo"], base_policy).should contain("--new-session")
    end

    it "omits --new-session when new_session is false" do
      policy = Cordon::Policy.build { |p| p.new_session = false }
      runner.build_argv(["echo"], policy).should_not contain("--new-session")
    end

    it "appends -- and the command at the end" do
      argv = runner.build_argv(["ls", "-la"], base_policy)
      sep = argv.index("--").not_nil!
      argv[(sep + 1)..].should eq(["ls", "-la"])
    end

    it "passes through policy env vars" do
      policy = Cordon::Policy.build { |p| p.env["MY_VAR"] = "hello" }
      argv = runner.build_argv(["echo"], policy)
      i = argv.index("MY_VAR")
      i.should_not be_nil
      argv[i.not_nil! + 1].should eq("hello")
    end

    it "adds --unsetenv for unset_env entries" do
      policy = Cordon::Policy.build { |p| p.unset_env << "SECRET" }
      argv = runner.build_argv(["echo"], policy)
      i = argv.index("--unsetenv")
      i.should_not be_nil
      argv[i.not_nil! + 1].should eq("SECRET")
    end

    describe "exec scoping (binary directories)" do
      it "does not mount /usr/bin, /bin, /usr/sbin, or /sbin by default" do
        # Regression test for the discovery that bwrap's mount namespace
        # has no permission distinct from "visible" — unconditionally
        # mounting binary directories would let a sandboxed process exec
        # any system binary (e.g. /usr/bin/ruby) regardless of what the
        # policy actually grants.
        argv = runner.build_argv(["/usr/bin/wc"], base_policy)
        ["/usr/bin", "/bin", "/usr/sbin", "/sbin"].each do |dir|
          argv.should_not contain(dir)
        end
      end

      it "still mounts system library paths unconditionally" do
        argv = runner.build_argv(["/usr/bin/wc"], base_policy)
        argv.should contain("/usr/lib")
      end

      it "restores /bin and /usr/bin when Preset::System is merged in" do
        # Integration check tying the exec-scoping fix and Preset::System
        # together: merging the preset (as documented) should actually
        # make system binaries mountable/exec-able again, not just appear
        # in the policy's read_only_paths.
        policy = base_policy.merge(Cordon::Preset::System::LINUX)
        argv = runner.build_argv(["/usr/bin/wc"], policy)

        ro_bind_pairs = [] of {String, String}
        argv.each_with_index do |token, i|
          next unless token == "--ro-bind"
          ro_bind_pairs << {argv[i + 1], argv[i + 2]}
        end

        ["/bin", "/usr/bin"].each do |dir|
          ro_bind_pairs.should contain({dir, dir})
        end
      end
    end

    describe "the target command gets no implicit mount" do
      # Hermetic dummy binary — avoids depending on where /usr/bin/echo
      # (or its symlink chain) actually lives on the test machine.
      # Dir.tempdir is pre-resolved via realpath so that literal and
      # resolved forms of paths beneath it agree (macOS CI runners mount
      # /tmp as a symlink to /private/tmp, and this spec runs there too).
      tmp_root = begin
        File.realpath(Dir.tempdir)
      rescue File::Error
        Dir.tempdir
      end
      root = File.join(tmp_root, "bwrap_root_#{Random::Secure.hex(4)}")
      bin_dir = File.join(root, "bin")
      dummy = File.join(bin_dir, "tool")

      before_each do
        Dir.mkdir_p(bin_dir)
        File.write(dummy, "")
        File.chmod(dummy, 0o755)
      end

      after_each do
        File.delete(dummy) if File.exists?(dummy)
        Dir.delete(bin_dir) if Dir.exists?(bin_dir)
        Dir.delete(root) if Dir.exists?(root)
      end

      it "does not bind-mount the command when the policy doesn't cover it" do
        # The central rule: naming a binary is not authority to run it.
        # The binary appears exactly once in argv — as the trailing
        # command after "--" — and gets no --ro-bind of its own, so it
        # will not exist inside the namespace and bwrap will fail its
        # execvp with ENOENT.
        argv = runner.build_argv([dummy], base_policy)
        argv.count { |e| e == dummy }.should eq(1)
        sep = argv.index("--").not_nil!
        argv[sep + 1].should eq(dummy)
      end

      it "does not bind-mount a bare command name resolved via PATH" do
        located = Process.find_executable("true")
        pending!("`true` not found on PATH") unless located

        argv = runner.build_argv(["true"], base_policy)
        real = File.realpath(located.not_nil!)
        argv.should_not contain(located)
        argv.should_not contain(real)
      end

      it "mounts the command only when the policy grants its location" do
        policy = Cordon::Policy.build { |p| p.read_only root }
        argv = runner.build_argv([dummy], policy)
        i = argv.index("--ro-bind").not_nil!
        argv[(i + 1)..(i + 2)].should eq([root, root])
      end
    end
  end

  # ── #run — real bwrap, real enforcement ──────────────────────────────
  # Everything above asserts on build_argv's OUTPUT (the argv shape).
  # These specs run that argv for real and check the OUTCOME — this is
  # the layer that would have caught the v0.5.1 implicit-exec-grant bug,
  # since that bug produced a "correct-looking" argv for the wrong
  # requirement. Skipped automatically wherever bwrap isn't installed
  # (e.g. local runs off Linux); CI's Linux job is where this matters.
  describe "#run" do
    pending_reason = "bwrap not available on this host"

    # build_argv does NOT resolve paths the way generate_profile does for
    # SBPL (see DEVELOPMENT.md "Path expansion") — --ro-bind/--bind use
    # the literal string handed to Policy#read_only/#read_write on both
    # sides. If that string and the string the sandboxed process's own
    # syscalls resolve to disagree (e.g. /tmp being a symlink, or a
    # distro-specific overlay), the mount silently binds the wrong
    # location and the process inside the cordon can't see the file
    # that's actually there — success? comes back false for a reason
    # that has nothing to do with the policy being tested. Pre-resolve
    # via File.realpath, same fix already applied by the "target
    # command gets no implicit mount" specs above, for the same reason.
    hermetic_tmp_dir = begin
      File.realpath(Dir.tempdir)
    rescue File::Error
      Dir.tempdir
    end

    it "shows the NVIDIA device nodes inside the sandbox only when allow_gpu is set" do
      pending!(pending_reason) unless runner.available?
      pending!("no NVIDIA device nodes on this host") unless nvidia_nodes_for_bwrap_spec?

      policy = base_policy.merge(Cordon::Preset::System::LINUX)
      char_device = ->(path : String) { ["/usr/bin/test", "-c", path] }

      runner.run(char_device.call("/dev/null"), policy).success?.should be_true
      runner.run(char_device.call("/dev/nvidiactl"), policy).success?.should be_false

      with_gpu = policy.merge(Cordon::Policy.build { |p| p.allow_gpu = true })
      runner.run(char_device.call("/dev/nvidiactl"), with_gpu).success?.should be_true
      runner.run(char_device.call("/dev/nvidia-uvm"), with_gpu).success?.should be_true
    end

    it "sets policy env inside the sandbox" do
      pending!(pending_reason) unless runner.available?

      policy = base_policy.merge(Cordon::Preset::System::LINUX)
        .merge(Cordon::Policy.build { |p| p.env["CORDON_SPEC_VAR"] = "value" })
      result = runner.run(["/usr/bin/printenv", "CORDON_SPEC_VAR"], policy)
      result.success?.should be_true
      result.stdout.should eq("value\n")
    end

    it "starts the command in working_dir" do
      pending!(pending_reason) unless runner.available?

      dir = File.join(hermetic_tmp_dir, "bwrap_wd_#{Random::Secure.hex(4)}")
      Dir.mkdir(dir)
      begin
        policy = base_policy.merge(Cordon::Preset::System::LINUX)
          .merge(Cordon::Policy.build do |p|
            p.read_write dir
            p.working_dir = dir
          end)
        result = runner.run(["/bin/pwd", "-P"], policy)
        result.stdout.should eq("#{dir}\n"), result.stderr
      ensure
        Dir.delete(dir)
      end
    end

    it "does not pass a parent variable outside the default set into the sandbox" do
      pending!(pending_reason) unless runner.available?

      # The negative case: a regression back to inheriting the parent's
      # environment would pass every positive env spec.
      with_env({"CORDON_SPEC_PRIVATE" => "secret"}) do
        policy = base_policy.merge(Cordon::Preset::System::LINUX)
        result = runner.run(["/usr/bin/printenv", "CORDON_SPEC_PRIVATE"], policy)
        result.success?.should be_false
        result.stdout.should be_empty
      end
    end

    it "refuses to read a file outside the policy" do
      pending!(pending_reason) unless runner.available?

      # Preset::System merged in so `cat` itself is reachable — the
      # assertion needs to fail because the TARGET file is outside the
      # policy, not because `cat` couldn't be exec'd at all. Without
      # this, the test would still pass, but for the wrong reason.
      File.tempfile("bwrap_run_deny_", dir: hermetic_tmp_dir) do |f|
        f.print("should not be readable")
        f.flush

        policy = base_policy.merge(Cordon::Preset::System::LINUX)
        result = runner.run(["cat", f.path], policy)
        result.success?.should be_false
      end
    end

    it "reads a file inside a granted read-only path" do
      pending!(pending_reason) unless runner.available?

      File.tempfile("bwrap_run_allow_", dir: hermetic_tmp_dir) do |f|
        f.print("hello from inside the cordon")
        f.flush

        policy = Cordon::Policy.build { |p| p.read_only File.dirname(f.path) }
          .merge(Cordon::Preset::System::LINUX)
        result = runner.run(["cat", f.path], policy)
        result.success?.should be_true
        result.stdout.should contain("hello from inside the cordon")
      end
    end

    it "cannot write to a path granted read-only" do
      pending!(pending_reason) unless runner.available?

      File.tempfile("bwrap_run_ro_write_", dir: hermetic_tmp_dir) do |f|
        f.print("original")
        f.flush

        policy = Cordon::Policy.build { |p| p.read_only File.dirname(f.path) }
          .merge(Cordon::Preset::System::LINUX)
        result = runner.run(["sh", "-c", "echo overwritten > #{f.path}"], policy)
        result.success?.should be_false
        File.read(f.path).should eq("original")
      end
    end

    it "writes to a path granted read-write" do
      rw_root = File.join(hermetic_tmp_dir, "bwrap_run_rw_test_#{Random::Secure.hex(4)}")
      Dir.mkdir_p(rw_root)
      target = File.join(rw_root, "out.txt")

      begin
        pending!(pending_reason) unless runner.available?

        policy = Cordon::Policy.build { |p| p.read_write rw_root }
          .merge(Cordon::Preset::System::LINUX)
        result = runner.run(["sh", "-c", "echo written > #{target}"], policy)
        result.success?.should be_true
        File.read(target).should eq("written\n")
      ensure
        File.delete(target) if File.exists?(target)
        Dir.delete(rw_root) if Dir.exists?(rw_root)
      end
    end

    it "cannot exec a system binary without Preset::System" do
      pending!(pending_reason) unless runner.available?

      File.tempfile("bwrap_exec_target_", dir: hermetic_tmp_dir) do |f|
        f.print("a\nb\nc\n")
        f.flush

        # No Preset::System, but the target file IS granted — a failure
        # here can only mean "couldn't exec wc", never "exec'd wc fine
        # but couldn't read the file", which would be the wrong reason.
        policy = Cordon::Policy.build { |p| p.read_only f.path }
        result = runner.run(["/usr/bin/wc", "-l", f.path], policy)
        result.success?.should be_false
      end
    end

    it "can exec a system binary once Preset::System is merged in" do
      pending!(pending_reason) unless runner.available?

      File.tempfile("bwrap_exec_target_", dir: hermetic_tmp_dir) do |f|
        f.print("a\nb\nc\n")
        f.flush

        # -l is POSIX-standard, supported identically by BSD wc (macOS)
        # and GNU wc (Linux) — avoids --version, which BSD wc rejects.
        # Passed a file argument rather than piping via stdin, since
        # Runner#execute doesn't wire up stdin and this shouldn't
        # depend on what the test runner's own stdin happens to be.
        policy = base_policy.merge(Cordon::Preset::System::LINUX)
          .merge(Cordon::Policy.build { |p| p.read_only f.path })
        result = runner.run(["/usr/bin/wc", "-l", f.path], policy)
        result.success?.should be_true
        result.stdout.should contain("3")
      end
    end

    it "runs a script via /bin/sh when shell is true" do
      pending!(pending_reason) unless runner.available?

      policy = base_policy.merge(Cordon::Preset::System::LINUX)
      result = runner.run(["echo hello from the shell"], policy, shell: true)
      result.success?.should be_true
      result.stdout.should contain("hello from the shell")
    end

    it "cannot run a shell script without /bin/sh exec-granted" do
      pending!(pending_reason) unless runner.available?

      # No Preset::System — /bin/sh itself isn't reachable, so this must
      # fail for that reason, not because the script content is wrong.
      result = runner.run(["echo hello"], base_policy, shell: true)
      result.success?.should be_false
    end

    it "raises when shell is true and more than one command element is given" do
      pending!(pending_reason) unless runner.available?

      policy = base_policy.merge(Cordon::Preset::System::LINUX)
      expect_raises(ArgumentError, /single command string/) do
        runner.run(["echo", "hello"], policy, shell: true)
      end
    end

    it "parses shell operators (redirection, &&) only when shell is true" do
      pending!(pending_reason) unless runner.available?

      rw_root = File.join(hermetic_tmp_dir, "bwrap_shell_ops_test_#{Random::Secure.hex(4)}")
      Dir.mkdir_p(rw_root)
      target = File.join(rw_root, "out.txt")
      script = "echo redirected > #{target} && cat #{target}"

      begin
        policy = Cordon::Policy.build { |p| p.read_write rw_root }
          .merge(Cordon::Preset::System::LINUX)

        # Without shell, command[0] is exec'd literally as a binary
        # name — "echo redirected > ... && cat ..." isn't a path to
        # anything, so this fails at exec time. It never reaches a
        # point where > or && could mean something, which is exactly
        # what "no shell involved" (see Runner#run) promises.
        direct_result = runner.run([script], policy, shell: false)
        direct_result.success?.should be_false
        File.exists?(target).should be_false

        # Same string, shell: true — /bin/sh parses the redirection
        # and the &&, so this only passes if shell mode is doing real
        # shell interpretation rather than, say, silently ignoring the
        # flag and falling back to direct exec.
        shell_result = runner.run([script], policy, shell: true)
        shell_result.success?.should be_true
        shell_result.stdout.should contain("redirected")
        File.read(target).should eq("redirected\n")
      ensure
        File.delete(target) if File.exists?(target)
        Dir.delete(rw_root) if Dir.exists?(rw_root)
      end
    end

    it "denies network access by default" do
      pending!(pending_reason) unless runner.available?
      pending!("nc not available on this host") unless Process.find_executable("nc")

      # A raw TCP connect via nc, not a DNS/lookup helper — a name
      # lookup can be satisfied by nscd over a socket outside the
      # namespace if nscd happens to be running on the host, so it
      # could "succeed" without the sandboxed process itself ever
      # touching the network. nc -w opens the socket directly,
      # in-process, so --unshare-net's actual effect is what's under
      # test. Connects to TEST-NET-1 (RFC 5737, never routed) with a
      # short timeout so it fails fast rather than hanging if this
      # spec is ever run unsandboxed.
      policy = base_policy.merge(Cordon::Preset::System::LINUX)
      result = runner.run(["nc", "-w", "2", "192.0.2.1", "80"], policy)
      result.success?.should be_false
    end
  end

  # Real-enforcement confirmation, exercised via the actual runner rather
  # than mocked — same rationale as the #run describe block above:
  # anything short of the real bwrap invocation could pass while hiding
  # a genuine host-level enforcement failure.
  describe "#confirm" do
    it "reports unavailable with a hint, without probing, when bwrap is missing" do
      pending!("bwrap is available on this host — nothing to test here") if runner.available?

      report = runner.confirm
      report.ok?.should be_false
      report.probes.size.should eq(1)
      report.probes.first.name.should eq("availability")
      report.hint.should_not be_nil
    end

    it "confirms isolation, grant, and network probes on a working host" do
      pending!("bwrap not available on this host") unless runner.available?

      report = runner.confirm
      report.runner_name.should eq("bwrap")

      isolation = report.probes.find { |p| p.name == "isolation" }.not_nil!
      grant = report.probes.find { |p| p.name == "grant" }.not_nil!
      isolation.skipped?.should be_false
      grant.skipped?.should be_false
      isolation.passed?.should be_true
      grant.passed?.should be_true

      network = report.probes.find { |p| p.name == "network" }.not_nil!
      unless network.skipped?
        network.passed?.should be_true
      end

      report.ok?.should be_true
    end
  end
end
