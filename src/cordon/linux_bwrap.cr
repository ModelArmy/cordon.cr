module Cordon
  # Linux sandbox runner using Bubblewrap (bwrap).
  #
  # bwrap uses unprivileged Linux user namespaces — no root required.
  # Rather than evaluating path rules at access time (like SBPL on macOS),
  # it constructs a fresh mount namespace: an allowlist view assembled from
  # explicit bind mounts. Anything not bound simply does not exist inside.
  #
  # Requires bwrap >= 0.3.0. Available on all major distributions:
  #   apt install bubblewrap
  #   dnf install bubblewrap
  #   pacman -S bubblewrap
  #
  # Note: some hardened kernels disable unprivileged user namespaces
  # (kernel.unprivileged_userns_clone=0). Call available? before use.
  class Bwrap < Runner
    BINARY = "bwrap"

    # Passed through from the parent environment after --clearenv.
    # Everything else is stripped; add to policy.env for additional vars.
    DEFAULT_ENV_PASSTHROUGH = %w[PATH TERM LANG LC_ALL LANGUAGE TZ]

    # Bound read-only with --ro-bind-try (silently skipped if absent).
    # Covers dynamic linker and shared-library paths across major Linux
    # distributions — needed for any dynamically-linked binary to start at
    # all, since the kernel loads the ELF interpreter (ld-linux.so) as part
    # of the same execve(2) that launches the target command.
    #
    # Binary directories (/usr/bin, /bin, /usr/sbin, /sbin) are
    # DELIBERATELY NOT included here. bwrap's mount namespace has no
    # concept of "exec permission" separate from "visible" — unlike SBPL
    # on macOS, which can grant file-read* without process-exec, a bind
    # mount makes a path both readable AND exec-able simultaneously. A
    # policy with no explicit grants would still be able to exec
    # /usr/bin/ruby, /usr/bin/python3, or anything else living in these
    # directories, if they were unconditionally mounted — the exact same
    # class of bypass fixed on the macOS side (see SandboxExec::BASELINE's
    # comment). If your command needs to shell out (e.g. via
    # system()/popen(), or a script with a #!/bin/sh line), merge in
    # Preset::System, which mounts these directories explicitly.
    SYSTEM_RO_PATHS = %w[
      /usr/lib
      /usr/lib64
      /lib
      /lib64
      /usr/share/locale
      /usr/share/zoneinfo
    ]

    # Directory holding the NVIDIA device nodes a policy's allow_gpu binds.
    getter dev_dir : String

    def initialize(@dev_dir : String = "/dev")
    end

    # Returns the names of the NVIDIA device nodes CUDA needs, found in
    # *dev_dir*: every per-GPU node (nvidia0, nvidia1, ...), then nvidiactl
    # and nvidia-uvm. Raises PolicyError naming what is missing.
    #
    #   Cordon::Bwrap.gpu_device_nodes # => ["nvidia0", "nvidiactl", "nvidia-uvm"]
    def self.gpu_device_nodes(dev_dir : String = "/dev") : Array(String)
      names = Dir.exists?(dev_dir) ? Dir.children(dev_dir) : [] of String
      gpus = names.select(&.matches?(/\Anvidia\d+\z/)).sort_by!(&.lchop("nvidia").to_i)
      shared = %w[nvidiactl nvidia-uvm]
      missing = shared.reject { |name| names.includes?(name) }
      missing.unshift("nvidia<N>") if gpus.empty?
      unless missing.empty?
        raise PolicyError.new(
          "allow_gpu: NVIDIA device nodes missing from #{dev_dir}: #{missing.join(", ")}. Is the NVIDIA driver loaded?"
        )
      end
      gpus + shared
    end

    def available? : Bool
      !Process.find_executable(BINARY).nil?
    end

    def name : String
      BINARY
    end

    # Omits --die-with-parent: bwrap replaces this process, so its parent
    # would be this process's parent (a shell, say), and the relaunched
    # program would die whenever that exits.
    def exec(command : Array(String), policy : Policy) : NoReturn
      raise RunnerUnavailableError.new(
        "#{BINARY} not found in PATH. Install bubblewrap and try again."
      ) unless available?

      replace_process(build_argv(command, policy, die_with_parent: false))
    end

    protected def launch(command : Array(String), policy : Policy, shell : Bool) : Launch
      raise RunnerUnavailableError.new(
        "#{BINARY} not found in PATH. Install bubblewrap and try again."
      ) unless available?

      Launch.new(build_argv(command, policy, shell))
    end

    # Returns the full argv that would be passed to the OS.
    # Useful for inspection, dry-run output, or logging.
    #
    # See Runner#run for *shell*'s contract. Raises PolicyError when the
    # policy sets allow_gpu and #gpu_device_nodes finds no usable GPU. With
    # *die_with_parent*, the
    # sandboxed command is killed when the process that started bwrap dies,
    # as #run and #spawn need; #exec turns it off.
    def build_argv(command : Array(String), policy : Policy, shell : Bool = false, *, die_with_parent : Bool = true) : Array(String)
      argv = [BINARY]

      # ── Environment ──────────────────────────────────────────────────
      # Start clean; pass through safe defaults, then policy overrides.
      argv << "--clearenv"

      DEFAULT_ENV_PASSTHROUGH.each do |key|
        if value = ENV[key]?
          argv.concat(["--setenv", key, value])
        end
      end

      policy.env.each do |key, value|
        argv.concat(["--setenv", key, value])
      end

      policy.unset_env.each do |key|
        argv.concat(["--unsetenv", key])
      end

      # ── Core mounts (needed by nearly all processes) ──────────────────
      argv.concat(["--proc", "/proc"])
      argv.concat(["--dev", "/dev"])

      # ── GPU: the NVIDIA device nodes, which --dev leaves out ──────────
      # --dev-bind, not --bind: only it allows device access.
      if policy.allow_gpu?
        Bwrap.gpu_device_nodes(@dev_dir).each do |name|
          argv.concat(["--dev-bind", File.join(@dev_dir, name), "/dev/#{name}"])
        end
      end

      # ── System library paths ──────────────────────────────────────────
      # --ro-bind-try: skip silently if path absent on this distro.
      SYSTEM_RO_PATHS.each do |path|
        argv.concat(["--ro-bind-try", path, path])
      end

      # ── Policy: read-only paths ───────────────────────────────────────
      policy.read_only_paths.each do |path|
        argv.concat(["--ro-bind", path, path])
      end

      # ── Policy: read-write paths ──────────────────────────────────────
      policy.read_write_paths.each do |path|
        argv.concat(["--bind", path, path])
      end

      # ── Policy: tmpfs scratch mounts ──────────────────────────────────
      # In-memory, not persisted, not visible from the host.
      policy.tmpfs_paths.each do |path|
        argv.concat(["--tmpfs", path])
      end

      # ── The target command gets no implicit mount ─────────────────────
      # Deliberately absent: nothing is bind-mounted on the target
      # command's behalf. The mounts above (system libraries plus whatever
      # the policy grants) are the entire filesystem the sandboxed process
      # sees. A command living outside them simply does not exist inside
      # the namespace, and bwrap reports:
      #
      #   bwrap: execvp /usr/bin/wc: No such file or directory
      #
      # That message is literally true — within the sandbox, it isn't
      # there — and is the intended outcome, not a bug to work around.
      # Note it is indistinguishable from a mistyped command name, since
      # bwrap has no way to tell the two apart; macOS reports the same
      # situation as EPERM instead. Callers parsing runner output should
      # treat both shapes as "command is outside the cordon".
      #
      # To run a command, grant it: read_only/read_write/tmpfs covering
      # its location, Preset::System for /bin and /usr/bin, or a toolchain
      # preset. See SYSTEM_RO_PATHS' comment for why a mount is
      # simultaneously a read grant and an exec grant on this platform.

      # ── Network namespace ─────────────────────────────────────────────
      # --unshare-net creates a fresh network namespace with no NICs.
      # Only loopback exists inside; no host network is reachable.
      if policy.allow_network?
        argv.concat(["--ro-bind-try", "/etc/resolv.conf", "/etc/resolv.conf"])
        argv.concat(["--ro-bind-try", "/etc/ssl", "/etc/ssl"])
        argv.concat(["--ro-bind-try", "/etc/ca-certificates", "/etc/ca-certificates"])
      else
        argv << "--unshare-net"
      end

      # ── Process isolation ─────────────────────────────────────────────
      # New PID namespace: sandboxed process sees itself as PID 1;
      # host process tree is not visible.
      argv << "--unshare-pid"

      # Killing the process that started bwrap kills the sandboxed command
      # too: the kernel signals bwrap's inner process, the namespace's init,
      # and every process in the namespace dies with it. The signal fires
      # when the thread that started bwrap exits (PR_SET_PDEATHSIG).
      argv << "--die-with-parent" if die_with_parent

      # New session: detach from controlling terminal (prevents TTY escapes).
      argv << "--new-session" if policy.new_session?

      # ── Working directory ─────────────────────────────────────────────
      if wd = policy.working_dir
        argv.concat(["--chdir", wd])
      end

      argv << "--"
      argv.concat(shell_wrap(command, shell))

      argv
    end

    # Translates *command* per *shell*'s contract (see Runner#run) into the
    # literal trailing argv bwrap will exec. Raises ArgumentError if *shell*
    # is true and *command* doesn't hold exactly one element — see Runner#run.
    private def shell_wrap(command : Array(String), shell : Bool) : Array(String)
      return command unless shell

      raise ArgumentError.new(
        "shell: true expects a single command string in command[0]; " \
        "build the full script yourself, no positional-arg forwarding is supported"
      ) unless command.size == 1

      ["/bin/sh", "-c", command[0]]
    end

    protected def unavailable_hint : String
      "bwrap not found on PATH. Install bubblewrap: " \
      "apt install bubblewrap / dnf install bubblewrap / pacman -S bubblewrap."
    end

    protected def failure_hint : String?
      <<-HINT
        bwrap is installed but at least one probe above didn't behave as
        expected. The most common causes, roughly in order of likelihood:

          - Unprivileged user namespaces are restricted. Since Ubuntu
            23.10/24.04, AppArmor restricts unprivileged user namespace
            creation by default (kernel.apparmor_restrict_unprivileged_userns
            sysctl), separately from the older, more widely known
            kernel.unprivileged_userns_clone=0 some distros/hardened kernels
            also set. Either one can make bwrap fail — sometimes with a
            clear "Permission denied" from bwrap itself, sometimes as a
            less obvious failure inside the sandboxed process. Check both:
              sysctl kernel.unprivileged_userns_clone
              sysctl kernel.apparmor_restrict_unprivileged_userns
            A non-zero value on either restricts unprivileged user
            namespaces; a system-wide AppArmor profile for bwrap
            (/etc/apparmor.d/bwrap or similar) can also need updating
            rather than the sysctl itself.
          - Running inside a container (Docker, Podman, CI runner) without
            the capabilities or seccomp policy bwrap's own namespace
            creation needs — this often looks identical to the userns case
            above from bwrap's own error output.
          - Inconsistent PATH resolution for a probed binary (cat/nc/curl/
            wget) between this process and the sandboxed one — check the
            probe's captured stderr above; "No such file or directory" from
            bwrap itself usually means this rather than a policy issue.

        DEVELOPMENT.md's "Linux" debugging section covers a local podman-
        compose workflow that reproduces a bwrap-in-container failure mode
        before it reaches production.
        HINT
    end
  end
end
