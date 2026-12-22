module Cordon
  # macOS sandbox runner using sandbox-exec and SBPL profiles.
  #
  # sandbox-exec wraps a process in Apple's Seatbelt framework (a MACF kernel
  # module). It evaluates a declarative SBPL (Sandbox Profile Language) policy
  # against every syscall the process makes; violations return EPERM.
  #
  # SBPL is a Scheme-like DSL. This runner generates a deny-default profile
  # and adds explicit allow rules derived from the policy.
  #
  # Deprecation note: sandbox-exec has been marked deprecated in macOS headers
  # since 10.8 but remains functional through current releases. No public
  # replacement exists for the ad-hoc CLI use case (App Sandbox requires code
  # signing and an app bundle). Used in production by Chromium and Firefox.
  #
  # The BASELINE constant contains the minimum permissions any process needs
  # to start under deny-default. Omitting any of these typically causes an
  # immediate crash or silent hang (dyld, Mach IPC, and sysctl are all gated).
  #
  # process-exec / process-exec-interpreter are deliberately NOT part of
  # BASELINE. `(allow process-exec)` with no path filter permits exec'ing ANY
  # binary on the filesystem, regardless of file-read* restrictions elsewhere
  # in the profile — Seatbelt does not cross-reference the two independent
  # permissions, and (deny default) does not implicitly couple "readable"
  # with "executable". A read-only or read-write policy that only grants
  # access to a workspace directory would still allow exec'ing e.g.
  # /usr/bin/ruby, /opt/homebrew/bin/*, or any other binary on the system —
  # entirely bypassing the intended containment. process-exec-interpreter
  # (governs the interpreter named on a script's #! line) is the same class
  # of bypass reached via a script instead of a direct exec, so it gets the
  # same treatment. Both are scoped per-profile in #generate_profile instead,
  # to exactly the paths already granted file-read* (read-only/read-write/
  # tmpfs) — and nothing else.
  #
  # In particular, the target command's own binary is NOT granted an
  # implicit exception. The policy defines the perimeter; a command that
  # lives outside it must be rejected, not admitted on the grounds that it
  # was the command asked for. Naming a binary is not authority to run it —
  # under the agent threat model the command string is precisely what the
  # untrusted party controls, so honouring it would let the sandboxed side
  # choose its own escape. Running a command therefore requires that the
  # policy already cover it (via read_only/read_write/tmpfs, Preset::System,
  # or a toolchain preset). Even system binaries like /bin/sh are NOT
  # exec-able by default. See DEVELOPMENT.md → "Why process-exec is not in
  # BASELINE".
  class SandboxExec < Runner
    BINARY = "sandbox-exec"

    # Passed through from the parent environment; everything else is
    # dropped. Add to policy.env for more. Bwrap's set plus PWD: getcwd(3)
    # fails with EPERM when the working directory isn't granted, and
    # Crystal programs built before 1.22.3, which look up the working
    # directory at start-up, then die before main unless PWD lets them
    # skip getcwd.
    DEFAULT_ENV_PASSTHROUGH = %w[PATH TERM LANG LC_ALL LANGUAGE TZ PWD]

    # IOKit user clients allow_gpu opens: the generic GPU entry point and the
    # Apple-silicon one. Metal runs with either alone; both are granted so
    # one disappearing from a macOS release leaves the other.
    GPU_USER_CLIENTS = %w[AGXDeviceUserClient IOGPUDeviceUserClient]

    # Whether this build can run the GPU rule: its user clients are Apple
    # silicon's.
    APPLE_SILICON = {{ flag?(:aarch64) }}

    BASELINE = <<-SBPL
      ; --- process lifecycle ---
      (allow process-fork)

      ; --- mach IPC: required by dyld and most system frameworks ---
      (allow mach-lookup)
      (allow mach-register)

      ; --- sysctl: read by libc on startup ---
      (allow sysctl-read)

      ; --- dyld, system frameworks, and basic device nodes ---
      ; /private/var/db/dyld             = Intel dyld shared cache
      ; /System/Volumes/Preboot/Cryptexes = Apple Silicon dyld shared cache (arm64)
      (allow file-read*
        (subpath "/usr/lib")
        (subpath "/usr/share")
        (subpath "/System/Library")
        (subpath "/System/Volumes/Preboot/Cryptexes")
        (subpath "/private/var/db/dyld")
        (literal "/dev/random")
        (literal "/dev/urandom"))

      ; --- common to write to `/dev/null` ---
      (allow file-read* file-write*
        (literal "/dev/null"))

      ; --- stat/readdir: needed broadly ---
      (allow file-read-metadata)

      ; --- root filesystem: required for path resolution ---
      ; ! Note that file-read-data (literal "/") grants read on the
      ;   root directory node only — not its contents. That's distinct
      ;   from (subpath "/") which would be a blanket allow on the
      ;   entire filesystem.
      (allow file-read-data (literal "/"))

      ; --- Darwin/CoreFoundation plumbing ---
      ; Hit by nearly any CF- or Foundation-linked process, not just one
      ; toolchain. Harmless if denied (caller falls back), but noisy.
      ; IPC objects are matched by name; literal matches only file paths.
      (allow ipc-posix-shm-read-data (ipc-posix-name "apple.shm.notification_center"))
      (allow file-read-data (literal "/Library/Preferences/Logging/com.apple.diagnosticd.filter.plist"))
      (allow file-read-data (literal "/dev/autofs_nowait"))

      ; --- Crystal runtime: one named POSIX semaphore per thread ---
      ; Crystal 1.22+ creates "/CRYSTAL/<thread id>" (O_CREAT | O_EXCL)
      ; for every thread, the main thread included, and unlinks it at
      ; once. Denied, the program hangs at startup without an error
      ; (crystal-lang/crystal#17685). Cordon.relaunch runs the caller's
      ; own Crystal binary in the sandbox, so every Crystal program needs
      ; this, not only the toolchain. Opening an existing semaphore stays
      ; denied, so a sandboxed process cannot signal another's threads.
      (allow ipc-posix-sem-create ipc-posix-sem-unlink
        (ipc-posix-name-prefix "/CRYSTAL/"))

      ; --- syslog ---
      ; syslog() connects to a Unix-domain socket, which Seatbelt classes
      ; as network-outbound — but it's local logging, not network access.
      ; Allow unconditionally rather than coupling it to allow_network.
      (allow network-outbound (literal "/private/var/run/syslog"))

      ; --- DNS resolver config ---
      ; resolv(3) reads these directly for hostname resolution — not via
      ; the system resolver APIs. Any process that does hostname lookup
      ; (Ruby resolv.rb, Python socket, Go net, etc.) needs both.
      ;
      ; Both paths require two literals each: the symlink the process opens
      ; and the real target the kernel resolves to. A deny at symlink
      ; traversal fires before the target rule is ever evaluated.
      ;   /etc/resolv.conf -> ../var/run/resolv.conf -> /private/var/run/resolv.conf
      ;   /etc/hosts       ->                        -> /private/etc/hosts
      (allow file-read-data
        (literal "/etc/resolv.conf")
        (literal "/private/var/run/resolv.conf")
        (literal "/etc/hosts")
        (literal "/private/etc/hosts"))

      ; --- timezone database ---
      ; Any process that formats a local time reads this: Ruby's Time,
      ; Python's zoneinfo, Go's time, and anything CoreFoundation-linked.
      ; Denied, libc silently falls back to UTC rather than erroring.
      ;
      ; /usr/share/zoneinfo LOOKS covered by the (subpath "/usr/share")
      ; grant above, but isn't — it is a symlink chain out of /usr/share,
      ; and Seatbelt matches the path the kernel resolves to:
      ;   /usr/share/zoneinfo
      ;     -> /var/db/timezone/zoneinfo
      ;     -> /var/db/timezone/tz/<VERSION>/zoneinfo
      ;     -> /private/var/db/timezone/tz/<VERSION>/zoneinfo
      ;
      ; The grant is therefore on /private/var/db/timezone as a whole,
      ; deliberately NOT on .../timezone/zoneinfo. <VERSION> is Apple's
      ; tzdata release (e.g. "2026c.1.0") and changes with system
      ; updates, so any rule naming it — or naming the zoneinfo symlink
      ; whose target sits beneath it — breaks on the next update. The
      ; wider subpath also covers the sibling `icutz` ICU blob, read by
      ; Foundation-linked processes.
      ;
      ; /etc/localtime is a separate entry point (libc reads it to find
      ; the LOCAL zone, where the rules above cover named zones). Its
      ; target resolves into the subpath already granted; these two
      ; literals cover traversing the symlink itself, in both the /etc
      ; and /private/etc forms.
      (allow file-read*
        (subpath "/private/var/db/timezone"))
      (allow file-read-data
        (literal "/etc/localtime")
        (literal "/private/etc/localtime"))

      SBPL

    def available? : Bool
      !Process.find_executable(BINARY).nil?
    end

    def name : String
      BINARY
    end

    # sandbox-exec becomes the command, and macOS has nothing like a PID
    # namespace or job object to end what it started.
    protected def leaves_descendants? : Bool
      true
    end

    def exec(command : Array(String), policy : Policy) : NoReturn
      raise RunnerUnavailableError.new(
        "#{BINARY} not found. It should be present at /usr/bin/sandbox-exec on macOS."
      ) unless available?

      require_gpu_support(policy)

      # Deliberately not cleaned up with begin/ensure: replace_process
      # never returns on success, so an ensure block would never run.
      # sandbox-exec itself reads the file after exec(2) replaces this
      # process image, so it must still exist at that point.
      # The OS reclaims /tmp on reboot; this leaks one file per relaunch
      # otherwise, same as any tempfile from a process that's killed hard.
      profile_file = File.tempfile("sbx_", ".sb")
      profile_file.print(generate_profile(policy))
      profile_file.flush
      profile_file.close

      replace_process([BINARY, "-f", profile_file.path, "--"] + command, environment(policy), policy.working_dir)
    end

    # Writes the SBPL profile to a tempfile, which the returned Launch
    # lists for deletion.
    protected def launch(command : Array(String), policy : Policy, shell : Bool) : Launch
      raise RunnerUnavailableError.new(
        "#{BINARY} not found. It should be present at /usr/bin/sandbox-exec on macOS."
      ) unless available?

      require_gpu_support(policy)

      profile = generate_profile(policy)
      script = shell_wrap(command, shell)
      profile_file = File.tempfile("sbx_", ".sb", &.print(profile))
      Launch.new([BINARY, "-f", profile_file.path, "--"] + script, [profile_file.path],
        environment(policy), policy.working_dir)
    end

    # Raises PolicyError when *policy* sets allow_gpu and this build is not
    # for Apple silicon, whose GPU classes the profile names.
    private def require_gpu_support(policy : Policy) : Nil
      return if APPLE_SILICON || !policy.allow_gpu?

      raise PolicyError.new(
        "allow_gpu is supported on Apple silicon only; Intel Macs' GPU classes have not been verified"
      )
    end

    # Returns the environment the sandboxed command starts with:
    # DEFAULT_ENV_PASSTHROUGH from the parent, with PWD naming
    # policy.working_dir when set, then policy.env, then policy.unset_env
    # removed. SBPL has no environment rules, so the
    # runner starts sandbox-exec with exactly this environment, which
    # sandbox-exec hands on to the command.
    #
    #   policy = Cordon::Policy.build { |p| p.env["APP_ENV"] = "sandbox" }
    #   Cordon::SandboxExec.new.environment(policy)["APP_ENV"] # => "sandbox"
    def environment(policy : Policy) : Hash(String, String)
      env = {} of String => String
      DEFAULT_ENV_PASSTHROUGH.each do |key|
        ENV[key]?.try { |value| env[key] = value }
      end
      policy.working_dir.try { |dir| env["PWD"] = File.expand_path(dir) }
      env.merge!(policy.env)
      policy.unset_env.each { |key| env.delete(key) }
      env
    end

    # Translates *command* per *shell*'s contract (see Runner#run) into the
    # literal trailing argv sandbox-exec will exec. Raises ArgumentError if
    # *shell* is true and *command* doesn't hold exactly one element.
    private def shell_wrap(command : Array(String), shell : Bool) : Array(String)
      return command unless shell

      raise ArgumentError.new(
        "shell: true expects a single command string in command[0]; " \
        "build the full script yourself, no positional-arg forwarding is supported"
      ) unless command.size == 1

      ["/bin/sh", "-c", command[0]]
    end

    # Returns the SBPL profile string for *policy*.
    # Useful for inspection, logging, or writing to disk without executing.
    #
    # Depends only on *policy* — the profile is the same whatever command is
    # eventually run under it, since no command receives an implicit grant
    # (see BASELINE's comment). This makes the profile fully inspectable
    # ahead of time: what `cordon inspect` prints is what will be enforced.
    #
    # All paths are resolved to their real, symlink-free form before being
    # written to the profile (see #resolve_path) — SBPL matches against the
    # path the kernel actually resolves to, not the string the caller wrote.
    # "./" or "~/.rubies" pointing through a symlink would silently match
    # nothing otherwise.
    def generate_profile(policy : Policy) : String
      String.build do |str|
        str << "(version 1)\n"
        str << "(deny default)\n\n"
        str << BASELINE
        str << "\n"

        # CoreFoundation reads this per-user file for legacy text encoding.
        # Harmless if denied, but it's $HOME-dependent so it can't live in
        # the static BASELINE constant.
        if home = ENV["HOME"]?
          str << "(allow file-read-data (literal #{File.join(home, ".CFUserTextEncoding").inspect}))\n\n"
        end

        # ── Read-only paths ───────────────────────────────────────────────
        unless policy.read_only_paths.empty?
          str << "(allow file-read*\n"
          policy.read_only_paths.each do |path|
            str << "  (subpath #{resolve_path(path).inspect})\n"
          end
          str << ")\n\n"
        end

        # ── Read-write paths ──────────────────────────────────────────────
        unless policy.read_write_paths.empty?
          str << "(allow file-read* file-write*\n"
          policy.read_write_paths.each do |path|
            str << "  (subpath #{resolve_path(path).inspect})\n"
          end
          str << ")\n\n"
        end

        # ── tmpfs paths ───────────────────────────────────────────────────
        # macOS has no tmpfs. We grant RW access to the existing path.
        # For true scratch isolation, pass a pre-created Dir.tempdir here.
        unless policy.tmpfs_paths.empty?
          str << "; tmpfs: no tmpfs on macOS — granting rw to existing paths\n"
          str << "(allow file-read* file-write*\n"
          policy.tmpfs_paths.each do |path|
            str << "  (subpath #{resolve_path(path).inspect})\n"
          end
          str << ")\n\n"
        end

        # ── process-exec: scoped, never blanket ─────────────────────────────
        # See BASELINE's comment for why this isn't unconditional. Exec is
        # allowed under exactly the paths already granted file-read* above
        # (read-only, read-write, tmpfs): a process that can read a binary's
        # bytes may exec it, and nothing outside those paths may be exec'd
        # at all — including the command this profile was built to run. If
        # the policy doesn't cover it, sandbox-exec fails its own execvp
        # with EPERM ("Operation not permitted"), which is the correct
        # answer: that binary is outside the cordon.
        #
        # No system binary directories (/bin, /usr/bin, etc.) are granted
        # here. That's a deliberate policy choice, not an oversight: macOS
        # ships its own python3/perl/etc. at those paths, so a blanket grant
        # would silently let a sandboxed process reach system interpreters
        # even when the caller's policy grants nothing at all — reproducing
        # a narrower version of the same class of bug this scoping exists to
        # close. If your command needs to shell out (e.g. via
        # system()/popen(), or a script with a #!/bin/sh line), merge in
        # Preset::System, which grants exactly this read-only (and thus
        # exec-eligible) — see preset docs for what it covers.
        exec_paths = (policy.read_only_paths +
                      policy.read_write_paths +
                      policy.tmpfs_paths).map { |path| resolve_path(path) }.uniq!

        unless exec_paths.empty?
          str << "(allow process-exec process-exec-interpreter\n"
          exec_paths.each do |path|
            str << "  (subpath #{path.inspect})\n"
          end
          str << ")\n\n"
        end

        # ── GPU (Metal) ───────────────────────────────────────────────────
        # Named user clients, not a blanket iokit-open, which would open
        # every IOKit service on the machine.
        if policy.allow_gpu?
          str << "(allow iokit-open (iokit-user-client-class #{GPU_USER_CLIENTS.map(&.inspect).join(" ")}))\n\n"
        end

        # ── Network ───────────────────────────────────────────────────────
        # Also grants the system TLS directory (OpenSSL/LibreSSL config,
        # CA bundle), mirroring Bwrap's /etc/ssl bind. /etc is a symlink
        # to /private/etc, and the resolved form alone is sufficient.
        if policy.allow_network?
          str << "(allow network-outbound)\n"
          str << "(allow network-inbound)\n"
          str << "(allow network-bind)\n"
          str << "(allow file-read* (subpath \"/private/etc/ssl\"))\n"
        end
      end
    end

    # Resolves *path* to its real, symlink-free absolute form.
    #
    # SBPL's `subpath`/`literal` rules are matched against the path the
    # kernel resolves to after following symlinks — not the string the
    # caller wrote. `/tmp` is itself a symlink to `/private/tmp` on macOS,
    # so even the common `tmpfs("/tmp")` case depends on this.
    #
    # Falls back to `File.expand_path` when the path doesn't exist yet —
    # `realpath` raises in that case, but `read_write_paths` may legitimately
    # name a path the sandboxed process will create.
    #
    # On a Windows host, reachable only through `cordon inspect --platform
    # macos`, *path* is returned verbatim: resolving it would consult the
    # Windows filesystem and yield a drive-letter path Seatbelt never matches.
    private def resolve_path(path : String) : String
      {% if flag?(:win32) %}
        path
      {% else %}
        begin
          File.realpath(path)
        rescue File::Error
          File.expand_path(path)
        end
      {% end %}
    end

    protected def unavailable_hint : String
      "sandbox-exec not found. It should be present at /usr/bin/sandbox-exec " \
      "on every macOS install — a missing binary here usually means a " \
      "non-standard PATH rather than a genuinely absent tool."
    end

    protected def failure_hint : String?
      <<-HINT
        sandbox-exec is installed but at least one probe above didn't behave
        as expected. sandbox-exec has been marked deprecated in macOS
        headers since 10.8 but remains functional through current releases;
        an outright failure to enforce is uncommon. Things worth checking:

          - System Integrity Protection (SIP) status: `csrutil status`.
            SIP being disabled doesn't usually break sandbox-exec itself,
            but an unusual security configuration is worth ruling out first.
          - Full Disk Access / other TCC (privacy) prompts intercepting the
            probe command before Seatbelt itself gets a say — check the
            probe's captured stderr above for a permission-style message
            that doesn't mention sandbox-exec or Seatbelt at all.
          - An MDM-managed or otherwise locked-down macOS install applying
            its own sandbox/system policy on top of Seatbelt.

        DEVELOPMENT.md's "macOS" debugging section covers streaming the
        live Seatbelt deny log (`log stream --predicate 'eventMessage
        contains "deny"'`), which is the most direct way to see what a
        probe was actually denied for.
        HINT
    end
  end
end
