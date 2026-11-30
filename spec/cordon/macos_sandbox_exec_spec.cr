require "../spec_helper"
require "file_utils"

describe Cordon::SandboxExec do
  runner = Cordon::SandboxExec.new
  base_policy = Cordon::Policy.new

  describe "#generate_profile" do
    it "starts with version and deny default" do
      profile = runner.generate_profile(base_policy)
      profile.should contain("(version 1)")
      profile.should contain("(deny default)")
    end

    it "includes the BASELINE" do
      profile = runner.generate_profile(base_policy)
      profile.should contain("(allow process-fork)")
      profile.should contain("(allow mach-lookup)")
      profile.should contain("(allow sysctl-read)")
      profile.should contain("/private/var/run/syslog")
      profile.should contain("/private/var/run/resolv.conf")
      profile.should contain("/etc/resolv.conf")
      profile.should contain("/private/etc/hosts")
      profile.should contain("/etc/hosts")
      profile.should contain("/private/var/db/timezone")
      profile.should contain("/etc/localtime")
      profile.should contain("/private/etc/localtime")
    end

    it "grants the timezone database by resolved path, not by version" do
      # /usr/share/zoneinfo is a symlink chain ending in a version-stamped
      # directory (/private/var/db/timezone/tz/<VERSION>/zoneinfo). A grant
      # naming either the /usr/share path or the zoneinfo leaf would match
      # nothing, and one naming <VERSION> would break on the next tzdata
      # update. Only the /private/var/db/timezone subpath is stable.
      profile = runner.generate_profile(base_policy)
      profile.should contain("(subpath \"/private/var/db/timezone\")")
      profile.should_not contain("(subpath \"/private/var/db/timezone/zoneinfo\")")
      profile.should_not contain("(subpath \"/usr/share/zoneinfo\")")
    end

    it "lets Crystal create and unlink its thread semaphores, and nothing more" do
      profile = runner.generate_profile(base_policy)
      profile.should contain("(allow ipc-posix-sem-create ipc-posix-sem-unlink")
      profile.should contain("(ipc-posix-name-prefix \"/CRYSTAL/\")")
      profile.should_not contain("ipc-posix-sem*")
      profile.should_not contain("ipc-posix-sem-open")
    end

    it "matches the notification-center shared memory by IPC name, not by path" do
      profile = runner.generate_profile(base_policy)
      profile.should contain(%((allow ipc-posix-shm-read-data (ipc-posix-name "apple.shm.notification_center"))))
      profile.should_not contain(%((literal "apple.shm.notification_center")))
    end

    it "does not grant blanket process-exec in BASELINE" do
      # Regression test for the discovery that (allow process-exec) with
      # no path filter permits exec'ing ANY binary regardless of the
      # policy's read restrictions. BASELINE itself must never contain
      # an unscoped grant; scoping happens per-profile instead.
      profile = runner.generate_profile(base_policy)
      profile.should_not contain("(allow process-exec)")
      profile.should_not contain("(allow process-exec-interpreter)")
    end

    it "grants read-only access to read_only_paths" do
      policy = Cordon::Policy.build { |p| p.read_only "/usr/share/myapp" }
      profile = runner.generate_profile(policy)
      profile.should contain("(allow file-read*")
      profile.should contain("/usr/share/myapp")
    end

    it "grants read-write access to read_write_paths" do
      policy = Cordon::Policy.build { |p| p.read_write "/tmp/work" }
      profile = runner.generate_profile(policy)
      profile.should contain("(allow file-read* file-write*")
      profile.should contain("/tmp/work")
    end

    it "grants read-write access to tmpfs_paths (no tmpfs on macOS)" do
      policy = Cordon::Policy.build { |p| p.tmpfs "/tmp/scratch" }
      profile = runner.generate_profile(policy)
      profile.should contain("(allow file-read* file-write*")
      profile.should contain("/tmp/scratch")
    end

    it "expands relative paths to absolute" do
      {% if flag?(:win32) %}
        pending!("resolves paths on the host filesystem; a Windows host passes paths through verbatim")
      {% end %}
      policy = Cordon::Policy.build { |p| p.read_only "." }
      profile = runner.generate_profile(policy)
      profile.should_not contain("\".\"/")
      profile.should contain(File.expand_path("."))
    end

    it "resolves symlinked paths to their real target, not the symlink" do
      {% if flag?(:win32) %}
        pending!("resolves paths on the host filesystem; a Windows host passes paths through verbatim")
      {% end %}
      # Built generically with a throwaway symlink rather than asserting
      # the macOS-specific /tmp -> /private/tmp mapping, since this spec
      # also runs under the Linux CI job where that symlink doesn't exist.
      real_dir = File.join(Dir.tempdir, "sbx_real_#{Random::Secure.hex(4)}")
      link_path = File.join(Dir.tempdir, "sbx_link_#{Random::Secure.hex(4)}")
      Dir.mkdir(real_dir)
      File.symlink(real_dir, link_path)

      begin
        policy = Cordon::Policy.build { |p| p.read_only link_path }
        profile = runner.generate_profile(policy)
        profile.should contain(File.realpath(real_dir))
        profile.should_not contain(link_path)
      ensure
        File.delete(link_path)
        Dir.delete(real_dir)
      end
    end

    it "falls back to expand_path for paths that don't exist yet" do
      policy = Cordon::Policy.build { |p| p.read_write "/tmp/sbx_does_not_exist_yet" }
      profile = runner.generate_profile(policy)
      profile.should contain("/tmp/sbx_does_not_exist_yet")
    end

    it "grants the GPU user clients by name when allow_gpu is true" do
      policy = Cordon::Policy.build { |p| p.allow_gpu = true }
      profile = runner.generate_profile(policy)
      profile.should contain(%((allow iokit-open (iokit-user-client-class "AGXDeviceUserClient" "IOGPUDeviceUserClient"))))
    end

    it "grants no IOKit access by default or as a blanket" do
      runner.generate_profile(base_policy).should_not contain("iokit-open")
      runner.generate_profile(Cordon::Policy.build { |p| p.allow_gpu = true }).should_not contain("(allow iokit-open)")
    end

    it "grants network access when allow_network is true" do
      policy = Cordon::Policy.build { |p| p.allow_network = true }
      profile = runner.generate_profile(policy)
      profile.should contain("(allow network-outbound)")
    end

    it "does not grant blanket network access by default" do
      # BASELINE always allows the syslog socket specifically (local
      # logging, not network access) — assert the absence of the bare,
      # unrestricted grant rather than the operation name itself.
      runner.generate_profile(base_policy).should_not contain("(allow network-outbound)")
    end

    it "grants the system TLS directory only when allow_network is true" do
      rule = %((allow file-read* (subpath "/private/etc/ssl")))
      network_policy = Cordon::Policy.build { |p| p.allow_network = true }
      runner.generate_profile(network_policy).should contain(rule)
      runner.generate_profile(base_policy).should_not contain("/private/etc/ssl")
    end

    it "grants nothing for working_dir; a path list must cover it" do
      policy = Cordon::Policy.build { |p| p.working_dir = "/tmp/myapp" }
      profile = runner.generate_profile(policy)
      profile.should_not contain("/tmp/myapp")
    end

    describe "process-exec scoping" do
      it "grants exec under read_only_paths but nothing outside them" do
        policy = Cordon::Policy.build { |p| p.read_only "/opt/homebrew/bin" }
        profile = runner.generate_profile(policy)
        profile.should contain("(allow process-exec process-exec-interpreter")
        profile.should contain("/opt/homebrew/bin")
      end

      it "grants exec under read_write_paths and tmpfs_paths too" do
        policy = Cordon::Policy.build do |p|
          p.read_write "/tmp/work"
          p.tmpfs "/tmp/scratch"
        end
        profile = runner.generate_profile(policy)
        exec_block = profile.partition("(allow process-exec process-exec-interpreter")[2]
        exec_block.should contain("/tmp/work")
        exec_block.should contain("/tmp/scratch")
      end

      it "does not grant exec on /bin or /usr/bin by default" do
        # Regression test for the original discovery: a policy with no
        # explicit grants must not let the sandboxed process exec system
        # binaries like /usr/bin/ruby.
        policy = Cordon::Policy.build { |p| p.read_only "/usr/share/myapp" }
        profile = runner.generate_profile(policy)
        profile.should_not contain("(subpath \"/usr/bin\")")
        profile.should_not contain("(subpath \"/bin\")")
      end

      it "does not grant exec on the command being run when the policy doesn't cover it" do
        # The central rule: naming a binary is not authority to run it.
        # The policy alone defines the perimeter, so a command living
        # outside it gets no grant and sandbox-exec will refuse the
        # execvp with EPERM at runtime.
        located = Process.find_executable("true")
        pending!("`true` not found on PATH") unless located

        policy = Cordon::Policy.build { |p| p.read_only "/usr/share/myapp" }
        profile = runner.generate_profile(policy)
        profile.should_not contain(File.realpath(located.not_nil!))
      end

      it "omits the process-exec rule entirely for an empty policy" do
        # Nothing is grantable, so there is no exec rule at all — not even
        # for the command the caller intends to run.
        # Note: BASELINE's own comments mention "process-exec" by name,
        # so this checks for the actual rule form, not the bare substring.
        profile = runner.generate_profile(base_policy)
        profile.should_not contain("(allow process-exec process-exec-interpreter")
      end

      it "deduplicates paths granted through more than one list" do
        policy = Cordon::Policy.build do |p|
          p.read_only "/tmp/shared"
          p.read_write "/tmp/shared"
        end
        profile = runner.generate_profile(policy)
        exec_block = profile.partition("(allow process-exec process-exec-interpreter")[2]
        exec_block.scan("/tmp/shared").size.should eq(1)
      end

      it "restores /bin and /usr/bin exec-eligibility when Preset::System is merged in" do
        # Integration check tying the exec-scoping fix and Preset::System
        # together: merging the preset (as documented) should actually
        # make system binaries exec-able again, not just appear in the
        # policy's read_only_paths.
        policy = base_policy.merge(Cordon::Preset::System::MACOS)
        profile = runner.generate_profile(policy)
        profile.should contain("(allow process-exec process-exec-interpreter")
        profile.should contain("/bin")
        profile.should contain("/usr/bin")
      end
    end
  end

  # ── #run — real sandbox-exec, real enforcement ───────────────────────
  # Everything above asserts on generate_profile's OUTPUT (the SBPL
  # text). These specs run that profile for real and check the OUTCOME —
  # the layer that would have caught the v0.5.1 implicit-exec-grant bug,
  # since that bug produced a "correct-looking" profile for the wrong
  # requirement. Skipped automatically wherever sandbox-exec isn't
  # available (e.g. local runs off macOS).
  describe "#environment" do
    it "passes the default set through from the parent" do
      with_env({"LANG" => "en_GB.UTF-8"}) do
        runner.environment(base_policy)["LANG"]?.should eq("en_GB.UTF-8")
      end
    end

    it "passes PWD through, so programs can find an ungranted working directory" do
      with_env({"PWD" => "/some/where"}) do
        runner.environment(base_policy)["PWD"]?.should eq("/some/where")
      end
    end

    it "sets PWD to working_dir when the policy sets one" do
      with_env({"PWD" => "/some/where"}) do
        policy = Cordon::Policy.build { |p| p.working_dir = "/tmp/work" }
        runner.environment(policy)["PWD"]?.should eq(File.expand_path("/tmp/work"))
      end
    end

    it "drops parent variables outside the default set" do
      with_env({"CORDON_SPEC_PRIVATE" => "secret"}) do
        runner.environment(base_policy).has_key?("CORDON_SPEC_PRIVATE").should be_false
      end
    end

    it "adds policy env, replacing a passthrough variable" do
      with_env({"LANG" => "en_GB.UTF-8"}) do
        policy = Cordon::Policy.build do |p|
          p.env["LANG"] = "ja_JP.UTF-8"
          p.env["CORDON_SPEC_VAR"] = "value"
        end
        env = runner.environment(policy)
        env["LANG"]?.should eq("ja_JP.UTF-8")
        env["CORDON_SPEC_VAR"]?.should eq("value")
      end
    end

    it "removes unset_env names, including passthrough and policy env ones" do
      with_env({"LANG" => "en_GB.UTF-8"}) do
        policy = Cordon::Policy.build do |p|
          p.env["CORDON_SPEC_VAR"] = "value"
          p.unset_env.concat(["LANG", "CORDON_SPEC_VAR"])
        end
        env = runner.environment(policy)
        env.has_key?("LANG").should be_false
        env.has_key?("CORDON_SPEC_VAR").should be_false
      end
    end
  end

  describe "#run" do
    pending_reason = "sandbox-exec not available on this host"

    it "refuses to read a file outside the policy" do
      pending!(pending_reason) unless runner.available?

      # Preset::System merged in so `cat` itself is reachable — the
      # assertion needs to fail because the TARGET file is outside the
      # policy, not because `cat` couldn't be exec'd at all (BASELINE
      # covers dyld/System/Library, not /bin or /usr/bin themselves).
      File.tempfile("sbx_run_deny_") do |f|
        f.print("should not be readable")
        f.flush

        policy = base_policy.merge(Cordon::Preset::System::MACOS)
        result = runner.run(["cat", f.path], policy)
        result.success?.should be_false
      end
    end

    it "reads a file inside a granted read-only path" do
      pending!(pending_reason) unless runner.available?

      File.tempfile("sbx_run_allow_") do |f|
        f.print("hello from inside the cordon")
        f.flush

        policy = Cordon::Policy.build { |p| p.read_only File.dirname(f.path) }
          .merge(Cordon::Preset::System::MACOS)
        result = runner.run(["cat", f.path], policy)
        result.success?.should be_true
        result.stdout.should contain("hello from inside the cordon")
      end
    end

    it "cannot write to a path granted read-only" do
      pending!(pending_reason) unless runner.available?

      File.tempfile("sbx_run_ro_write_") do |f|
        f.print("original")
        f.flush

        policy = Cordon::Policy.build { |p| p.read_only File.dirname(f.path) }
          .merge(Cordon::Preset::System::MACOS)
        result = runner.run(["sh", "-c", "echo overwritten > #{f.path}"], policy)
        result.success?.should be_false
        File.read(f.path).should eq("original")
      end
    end

    it "writes to a path granted read-write" do
      Dir.mkdir_p("/tmp/sbx_run_rw_test") unless Dir.exists?("/tmp/sbx_run_rw_test")
      target = "/tmp/sbx_run_rw_test/out_#{Random::Secure.hex(4)}.txt"

      begin
        pending!(pending_reason) unless runner.available?

        policy = Cordon::Policy.build { |p| p.read_write "/tmp/sbx_run_rw_test" }
          .merge(Cordon::Preset::System::MACOS)
        result = runner.run(["sh", "-c", "echo written > #{target}"], policy)
        result.success?.should be_true
        File.read(target).should eq("written\n")
      ensure
        File.delete(target) if File.exists?(target)
      end
    end

    it "cannot exec a system binary without Preset::System" do
      pending!(pending_reason) unless runner.available?

      File.tempfile("sbx_exec_target_") do |f|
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

      File.tempfile("sbx_exec_target_") do |f|
        f.print("a\nb\nc\n")
        f.flush

        # -l is POSIX-standard, supported identically by BSD wc (macOS)
        # and GNU wc (Linux) — avoids --version, which BSD wc rejects
        # as an unknown option (this is what actually broke here: BSD
        # wc has no --version flag, so the command itself failed before
        # sandboxing was even relevant). Passed a file argument rather
        # than piping via stdin, since Runner#execute doesn't wire up
        # stdin and this shouldn't depend on what the test runner's own
        # stdin happens to be.
        policy = base_policy.merge(Cordon::Preset::System::MACOS)
          .merge(Cordon::Policy.build { |p| p.read_only f.path })
        result = runner.run(["/usr/bin/wc", "-l", f.path], policy)
        result.success?.should be_true
        result.stdout.should contain("3")
      end
    end

    it "can read the timezone database for a named zone" do
      pending!(pending_reason) unless runner.available?

      # Asia/Tokyo is chosen because it has no daylight saving and a
      # stable abbreviation, so the expected output doesn't depend on
      # the date or on the host's own timezone. When the zoneinfo tree
      # is denied, libc doesn't error — it silently falls back to UTC,
      # so asserting on the abbreviation is what actually catches the
      # regression. Asserting success? alone would pass either way.
      policy = base_policy.merge(Cordon::Preset::System::MACOS)
        .merge(Cordon::Policy.build { |p| p.env["TZ"] = "Asia/Tokyo" })
      result = runner.run(["/bin/date", "+%Z"], policy)
      result.success?.should be_true
      result.stdout.strip.should eq("JST")
    end

    it "sets policy env inside the sandbox" do
      pending!(pending_reason) unless runner.available?

      policy = base_policy.merge(Cordon::Preset::System::MACOS)
        .merge(Cordon::Policy.build { |p| p.env["CORDON_SPEC_VAR"] = "value" })
      result = runner.run(["/usr/bin/printenv", "CORDON_SPEC_VAR"], policy)
      result.success?.should be_true
      result.stdout.should eq("value\n")
    end

    it "starts the command in working_dir, with PWD naming it" do
      pending!(pending_reason) unless runner.available?

      dir = File.tempname("sbx_wd_")
      Dir.mkdir(dir)
      begin
        policy = base_policy.merge(Cordon::Preset::System::MACOS)
          .merge(Cordon::Policy.build do |p|
            p.read_only dir
            p.working_dir = dir
          end)
        physical = runner.run(["/bin/pwd", "-P"], policy)
        physical.stdout.should eq("#{File.realpath(dir)}\n"), physical.stderr
        logical = runner.run(["/bin/pwd", "-L"], policy)
        logical.stdout.should eq("#{File.expand_path(dir)}\n"), logical.stderr
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "does not pass a parent variable outside the default set into the sandbox" do
      pending!(pending_reason) unless runner.available?

      # The negative case: a regression back to inheriting the parent's
      # environment would pass every positive env spec.
      with_env({"CORDON_SPEC_PRIVATE" => "secret"}) do
        policy = base_policy.merge(Cordon::Preset::System::MACOS)
        result = runner.run(["/usr/bin/printenv", "CORDON_SPEC_PRIVATE"], policy)
        result.success?.should be_false
        result.stdout.should be_empty
      end
    end

    it "runs a program built by Crystal" do
      pending!(pending_reason) unless runner.available?
      pending!("crystal not found on PATH") unless Process.find_executable("crystal")

      # From Crystal 1.22 every thread creates a named semaphore; without
      # BASELINE's grant the program spins forever instead of failing, so
      # the output is read with a timeout. Built with an older Crystal,
      # this passes with or without the grant.
      dir = File.tempname("sbx_crystal_")
      Dir.mkdir(dir)
      begin
        source = File.join(dir, "hello.cr")
        binary = File.join(dir, "hello")
        File.write(source, %(puts "hello from crystal"))
        Process.run("crystal", ["build", source, "-o", binary], error: :inherit).success?.should be_true

        policy = Cordon::Preset::Brew.for_current_platform.merge(Cordon::Policy.build { |p| p.read_only dir })
        output = runner.spawn([binary], policy, output: :pipe) do |process|
          read = Channel(String).new(1)
          spawn { read.send(process.output.gets_to_end) }
          select
          when text = read.receive then text
          when timeout(30.seconds) then nil
          end
        end
        output.should eq("hello from crystal\n")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "runs a script via /bin/sh when shell is true" do
      pending!(pending_reason) unless runner.available?

      policy = base_policy.merge(Cordon::Preset::System::MACOS)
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

      policy = base_policy.merge(Cordon::Preset::System::MACOS)
      expect_raises(ArgumentError, /single command string/) do
        runner.run(["echo", "hello"], policy, shell: true)
      end
    end

    it "parses shell operators (redirection, &&) only when shell is true" do
      pending!(pending_reason) unless runner.available?

      rw_root = "/tmp/sbx_shell_ops_test_#{Random::Secure.hex(4)}"
      Dir.mkdir_p(rw_root)
      target = File.join(rw_root, "out.txt")
      script = "echo redirected > #{target} && cat #{target}"

      begin
        policy = Cordon::Policy.build { |p| p.read_write rw_root }
          .merge(Cordon::Preset::System::MACOS)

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

    it "lets a LibreSSL-linked tool load its config when allow_network is true" do
      pending!(pending_reason) unless runner.available?

      # curl loads /private/etc/ssl/openssl.cnf at startup and exits with
      # "Auto configuration failed" if denied. TEST-NET-1 (RFC 5737) is
      # never routed, so the connection itself fails without depending
      # on external network access; only the failure kind is asserted.
      policy = Cordon::Policy.build { |p| p.allow_network = true }
        .merge(Cordon::Preset::System::MACOS)
      result = runner.run(["/usr/bin/curl", "-sS", "--max-time", "2", "https://192.0.2.1"], policy)
      result.stderr.should_not contain("Auto configuration failed")
      {7, 28}.should contain(result.exit_code)
    end

    it "denies network access by default" do
      pending!(pending_reason) unless runner.available?
      pending!("nc not available on this host") unless Process.find_executable("nc")

      # A raw TCP connect via /usr/bin/nc, not a DNS/lookup helper —
      # tools like dscacheutil proxy through mDNSResponder over a
      # mach-lookup socket (which BASELINE always allows), so they'd
      # "succeed" without the sandboxed process itself ever needing
      # network-outbound. nc -w opens the socket directly, in-process,
      # so this actually exercises the grant being tested. Connects to
      # TEST-NET-1 (RFC 5737, never routed) with a short timeout so it
      # fails fast on an unsandboxed run too if this spec is ever
      # copy-pasted somewhere without the policy — it should never
      # hang waiting on a real host.
      policy = base_policy.merge(Cordon::Preset::System::MACOS)
      result = runner.run(["nc", "-w", "2", "192.0.2.1", "80"], policy)
      result.success?.should be_false
    end
  end

  describe "#spawn" do
    it "starts the command with the policy's environment, not the parent's" do
      pending!("sandbox-exec not available on this host") unless runner.available?

      with_env({"CORDON_SPEC_PRIVATE" => "secret"}) do
        policy = Cordon::Preset::System::MACOS
          .merge(Cordon::Policy.build { |p| p.env["CORDON_SPEC_VAR"] = "value" })
        output = runner.spawn(["/usr/bin/printenv"], policy, output: :pipe, &.output.gets_to_end)
        output.should contain("CORDON_SPEC_VAR=value\n")
        output.should_not contain("CORDON_SPEC_PRIVATE")
      end
    end

    it "deletes its profile once the spawned command has exited" do
      pending!("sandbox-exec not available on this host") unless runner.available?

      profiles = -> { Dir.glob(File.join(Dir.tempdir, "sbx_*.sb")) }
      before = profiles.call
      runner.spawn(["true"], Cordon::Preset::System::MACOS) { }
      profiles.call.should eq(before)
    end
  end

  # Cordon.relaunch replaces the calling process, so it runs in
  # spec/support/exec_helper.cr, built here rather than in CI.
  describe ".relaunch" do
    it "relaunches the program inside the sandbox, once" do
      pending!("sandbox-exec not available on this host") unless runner.available?
      pending!("crystal not found on PATH") unless Process.find_executable("crystal")

      # The depth counter reaches the relaunched copy only through
      # policy.env. Without it the copy relaunches again, and fails.
      dir = File.tempname("sbx_relaunch_")
      outside = File.tempname("sbx_relaunch_outside_")
      Dir.mkdir(dir)
      Dir.mkdir(outside)
      begin
        helper = File.join(dir, "exec-helper")
        source = File.join(__DIR__, "..", "support", "exec_helper.cr")
        Process.run("crystal", ["build", source, "-o", helper], error: :inherit).success?.should be_true
        target = File.join(outside, "secret.txt")
        File.write(target, "not for the cordon")

        output = IO::Memory.new
        status = Process.run(helper, ["relaunch", target, dir], output: output, error: output)
        output.to_s.should contain("relaunched depth=1")
        output.to_s.should contain("outside read: denied")
        status.exit_code.should eq(3), output.to_s
      ensure
        FileUtils.rm_rf(dir)
        FileUtils.rm_rf(outside)
      end
    end
  end

  # Symmetric with linux_bwrap_spec.cr's #confirm block — see that file's
  # comment for why this runs the real runner rather than a mock.
  describe "#confirm" do
    it "reports unavailable with a hint, without probing, when sandbox-exec is missing" do
      pending!("sandbox-exec is available on this host — nothing to test here") if runner.available?

      report = runner.confirm
      report.ok?.should be_false
      report.probes.size.should eq(1)
      report.probes.first.name.should eq("availability")
      report.hint.should_not be_nil
    end

    it "confirms isolation, grant, and network probes on a working host" do
      pending!("sandbox-exec not available on this host") unless runner.available?

      report = runner.confirm
      report.runner_name.should eq("sandbox-exec")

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
