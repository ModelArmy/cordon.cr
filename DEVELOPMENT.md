# Cordon Development

## Dependencies

1. Make sure you have `ops` installed, in one of the following ways:
   - as a gem via `gem install ops_team` or
   - as a tool via `brew tap nickthecook/crops && brew install ops`
2. If you are not using macOS, or a Linux that uses `apt`, please [install Crystal](https://crystal-lang.org/install/)

## Getting started

Command                        |Description                                                                  
-------------------------------|-----------------------------------------------------------------------------
`ops up`                       |Gets everything set up including `crystal` via `apt` or `brew` if applicable.
`ops build-debug` or `ops bd`  |Make a debug build of `cordon`, in `bin/debug` folder.                       
`ops build-release` or `ops br`|Make a release / production build of `cordon`, in `bin/release` folder.      
`ops lint`                     |Run `ameba` on the source code.                                              
`ops test`                     |Run `crystal spec` on the source code.                                       
`ops clean`                    |Remove debug and release build files.                                        
`ops wipe`                     |In addition to cleaning, remove all compiler caches.                         

### Build and run for development

Compile and run the `cordon` CLI as follows. Note that we use `--` separator twice, first to tell `crystal` which parameters to pass on to the running program, the second is to `cordon` so it knows the command to run in the sandbox.

```
ops run src/cordon_main.cr -- run --policy YOUR_POLICY.json -- YOUR_COMMAND
```

### Build to run later

Run `ops build-release` to make a release build in `bin/release/`.

Run `ops build-debug` to make a debug build in `bin/debug/`.

## How Cordon works

### Design overview

Cordon is a thin translation layer. The core idea is that Linux (`bwrap`) and macOS (`sandbox-exec`) both let you wrap an arbitrary command in a sandbox — the same shape, different native languages. Cordon defines a platform-agnostic `Policy` that describes *what a process should be allowed to do*, and a `Runner` per platform that translates that policy into a native invocation.

```mermaid
---
displayMode: compact
config:
  layout: elk
  themeVariables:
    fontSize: 12px
---
flowchart TD
    P["Policy\n(platform-agnostic)"]
    R["Runner\n(platform-specific)"]
    N["Native invocation\nbwrap flags · SBPL profile"]
    C["Sandboxed child process"]

    P -->|"translated by"| R
    R -->|"produces"| N
    N -->|"executes"| C
```

Nothing in `Policy` knows about bwrap or SBPL. Nothing in a `Runner` is exposed at the library API surface beyond `available?`, `run`, `spawn` and `exec`. This makes it straightforward to add a new platform without touching anything else.

The library entry point (`cordon.cr`) and the CLI entry point (`cordon_main.cr`) are intentionally separate files. Users who `require "cordon"` get the library with no CLI code. The CLI requires the library and adds the `Cordon::CLI` module on top.

### The Policy

`Cordon::Policy` is a plain data class that captures what a sandboxed process is permitted to access. Every field has a safe default (deny network, empty path lists, new session). The full set of dimensions:

Field             |Type                  |Default|Meaning                                              
------------------|----------------------|-------|-----------------------------------------------------
`read_only_paths` |`Array(String)`       |`[]`   |Paths the process may read but not write.            
`read_write_paths`|`Array(String)`       |`[]`   |Paths the process may read and write.                
`tmpfs_paths`     |`Array(String)`       |`[]`   |Scratch paths (in-memory tmpfs on Linux; see below). 
`allow_network`   |`Bool`                |`false`|Whether outbound network access is permitted.        
`allow_gpu`       |`Bool`                |`false`|Whether the command may use the GPU (see GPU access).
`working_dir`     |`String?`             |`nil`  |Working directory inside the sandbox.                
`env`             |`Hash(String, String)`|`{}`   |Env vars to set inside the sandbox.                  
`unset_env`       |`Array(String)`       |`[]`   |Env vars to remove, passthrough ones included.       
`new_session`     |`Bool`                |`true` |Start a new session (setsid), preventing TTY escapes.

`Policy` includes `JSON::Serializable`, so it round-trips to and from JSON with no extra code. Field defaults are declared inline on the properties (not in `initialize`) because `JSON::Serializable` generates its own initializer — defaults in `initialize` would be ignored when deserialising. A minimal valid policy file is `{}`.

Policies can be constructed programmatically via the `build` class method or loaded from a JSON file:

```crystal
# Programmatic
policy = Cordon::Policy.build do |policy|
  policy.read_only "/usr/share/myapp"
  policy.read_write "/tmp/workspace"
  policy.allow_network = false
end

# From file
policy = Cordon::Policy.from_json(File.read("policy.json"))
```

**Merging policies.** `Policy#merge(other)` returns a new `Policy` that combines `self` and `other`. Neither original is modified. Merge rules by field type:

Field type                           |Rule                                      
-------------------------------------|------------------------------------------
Array fields (`*_paths`, `unset_env`)|Union, duplicates removed, order preserved
`allow_network`, `allow_gpu`         |`true` if either is true (OR)             
`new_session`                        |`true` if either is true (OR — safer)     
`working_dir`                        |`other` wins if set, else `self`          
`env` hash                           |Merged; `other` wins on key collision     

Merge is the intended composition mechanism — build small, focused policies and combine them rather than constructing one large policy per use case.

**Presets.** `Cordon::Preset` contains pre-built `Policy` constants for common toolchains. Each preset is a normal `Policy` object and composes via `merge`:

```crystal
policy = my_policy.merge(Cordon::Preset::Brew::MACOS_ARM)
```

Preset files live in `src/cordon/presets/`. `cordon.cr` requires the whole directory via a wildcard (`require "./cordon/presets/*"`), so adding a new preset means adding a file there and specs — no `require` changes needed. See [Adding a new preset](#adding-a-new-preset) for the full checklist.

**Static presets vs. builders.** Some toolchains have a fixed, predictable install layout (Homebrew, system packages) — these are plain `Policy` constants. Others are installed by a version manager (rbenv, asdf, ruby-install, pyenv) where the install root varies at runtime and can't be known in advance. For those, expose a `for_executable(path)` class method instead of a constant — see `Preset::Ruby.for_executable` for the pattern: resolve the binary's real path via `File.realpath` (handles symlinked installs transparently), derive the install root from the resolved path, and build a `Policy` from that. Shim-based managers (rbenv, asdf) intercept execution via a wrapper script rather than a symlink — callers must resolve the real binary first (`rbenv which ruby`) before passing it in, since `realpath` on a shim just returns the shim.

### The Runner abstraction

`Cordon::Runner` is an abstract class. Each runner implements:

```crystal
abstract def available? : Bool
abstract def name : String
abstract def exec(command : Array(String), policy : Policy) : NoReturn
protected abstract def launch(command : Array(String), policy : Policy, shell : Bool) : Launch
```

`available?` checks whether the underlying sandbox binary exists on the current host. `launch` performs the translation: it returns a `Launch`, the argv that starts the command in the sandbox, any files the launcher reads (only macOS has one, its SBPL profile), and optionally the environment and directory the launcher starts in (only macOS sets them; see [The environment](#the-environment) and [the macOS runner](#macos-the-sandboxexec-runner)). `launch` also raises the errors a caller should see before anything starts (`RunnerUnavailableError`, `PolicyError`, `ArgumentError`).

The base class builds both ways of running a command on `launch`, so they cannot drift apart:

- `run` waits for the command and returns a `Result` with `exit_code`, `stdout`, and `stderr`, via the protected `execute(invocation)` helper, then deletes the launch's files.
- `spawn` yields the running process to a block; see [Spawning](#spawning-runnerspawn--cordonspawn).

`Cordon::Result` is a struct (value type) with `success?` as a convenience predicate over `exit_code == 0`.

Exit codes follow Unix conventions. When the sandboxed process exits via signal rather than normally, `execute` maps it to `128 + signal_number` (e.g. SIGABRT = signal 6 → exit code 134). `Process::Status#exit_code` raises on signal exits, so the mapping is done via `exit_signal?` before falling back.

**`exec` vs `run`.** `run` spawns a child and captures its output; the calling process survives and gets a `Result` back. `exec` replaces the calling process's image entirely — same call shape as libc's `execve(2)` — and only returns if the underlying `Process.exec` call itself fails, hence the `NoReturn` return type. Both build the same native representation (`build_argv` on `Bwrap`, `generate_profile` on `SandboxExec`); `exec` just hands that off to the protected `replace_process(argv, env)` helper instead of `execute(invocation)`. This is what `Cordon.relaunch` uses (see below) — no runner-specific logic is duplicated between the two paths.

One asymmetry worth knowing: `SandboxExec#launch` writes its SBPL profile to a tempfile, which `run` and `spawn` delete once the child exits. `SandboxExec#exec` cannot do that — `replace_process` never returns on success, so an `ensure` after it would never run, and `sandbox-exec` needs the profile file to still exist *after* `execve` replaces the process image (it's read by the newly-exec'd `sandbox-exec` binary, not by anything still resident from the old image). So the tempfile is deliberately left on disk; the OS reclaims `/tmp` on reboot, same as any tempfile belonging to a process that's killed hard rather than exiting cleanly.

### Shell mode (`shell: true`)

`run` and `spawn` take `shell: true` for a command that is a script rather than an argv. `command` must then hold exactly one element, the whole script, or `launch` raises `ArgumentError`. Each runner's `launch` applies the wrapping, so `run` and `spawn` share it: `/bin/sh -c <script>` on macOS and Linux, `cmd.exe /d /s /c "<script>"` on Windows.

**No positional arguments.** Unlike Crystal's own `Process.new(..., shell: true)`, there is no way to pass arguments beside the script. A caller interpolates data into the script itself, which keeps the injection surface visible at the call site rather than hidden in an argument list the shell may reinterpret.

**The shell needs a grant.** On macOS and Linux `/bin/sh` is not implicitly executable; merge `Preset::System` or grant it. On Windows `cmd.exe` lives in `C:\Windows`, which is executable without a grant.

**Windows batch files.** A `.bat` or `.cmd` file is refused as `command[0]` unless `shell: true`: `cmd.exe` parses a batch file's arguments by its own rules, which defeat the argument quoting `Process` applies (the "BatBadBut" class of injection).

**`exec` and `relaunch` have no shell mode**, deliberately: they replace the caller with a known program.

### Confirming enforcement (`Runner#confirm` / `Cordon.confirm`)

`available?` only checks that the sandbox binary is on `PATH` — it can't see kernel restrictions (e.g. unprivileged user namespaces disabled, or AppArmor/SELinux restricting them), a container missing the right capabilities, or any other reason the tool might be present but non-functional. Some of these failure modes are silent: the tool exits `0` without actually confining the process, which `available?` has no way to detect at all — this is the gap `confirm` exists to close.

`confirm` runs a handful of real, spawned probes through the same `#run` path the runner's public API uses, and returns a `ConfirmReport`:

```mermaid
---
displayMode: compact
config:
  layout: elk
  themeVariables:
    fontSize: 12px
---
flowchart TD
    A[confirm] --> B{{available?}}
    B -->|No| C[Report: availability probe failed\n+ unavailable_hint]
    B -->|Yes| D{{Preset::System\nfor this platform?}}
    D -->|No| E[Report: probes skipped\nnothing to exec probe commands with]
    D -->|Yes| F[Isolation probe:\ndeny read outside policy]
    F --> G[Grant probe:\nallow read inside granted path]
    G --> H[Network probe:\ndeny outbound by default]
    H --> I{{Any probe failed?}}
    I -->|Yes| J[Report: failure_hint attached]
    I -->|No| K[Report: ok]
```

The isolation and grant probes mirror the pattern established by the `#run` specs: `Preset::System` is merged in so `cat` itself is exec-able, then a canary file is read from a path that's *not* granted (must fail) and then explicitly granted (must succeed and match content) — proving both that access is really denied and that the runner isn't just failing closed on everything. The network probe does the same for `allow_network`'s default-`false`, using a raw TCP connect to a TEST-NET-1 address (RFC 5737, never routed) rather than a DNS/lookup helper, for the same reason the `#run` specs do: a lookup can be satisfied by a system resolver daemon outside the sandbox's own network grant. A TEST-NET address never answers, though, so the probe cannot tell a sandbox that blocked the connection from one that let it through to nowhere; pairing it with an allowed probe to a reachable address, as the Windows enforcement specs do, is tracked in [#43](https://github.com/ModelArmy/cordon.cr/issues/43).

**Tool fallback for the network probe.** Not every environment ships `nc` — `confirm_network_command` tries `nc`, then `curl`, then `wget`, in that order, and skips the network probe (rather than failing it) if none are found. A skipped probe is reported distinctly from a failed one; `ConfirmReport#ok?` requires at least one probe to have actually run, so an all-skipped report reads as "inconclusive," not "confirmed."

**Diagnosing failures.** Each `ProbeResult` carries captured `stdout`/`stderr`/`exit_code`, and each runner overrides `failure_hint` with platform-specific troubleshooting text — for Linux, the AppArmor-restricted-unprivileged-userns default on Ubuntu 23.10+/24.04+ and the older `kernel.unprivileged_userns_clone` sysctl; for macOS, SIP/TCC and MDM-managed configurations. `ConfirmReport#to_s` renders the whole thing — probe-by-probe status, captured output on failure, and the hint — as one block suitable for logging directly.

CLI: `cordon confirm` (add `--json` for machine-readable output); exits `0` if `ok?`, `1` otherwise. This is a heavier check than `cordon check` (which only reports `available?`) — it spawns several subprocesses — so it's meant to be run explicitly (e.g. once at agent startup, or by an end user reporting a "sandboxing doesn't seem to work" problem), not on every `run`.

### Spawning (`Runner#spawn` / `Cordon.spawn`)

`run` suits one-shot commands. A command that talks to its caller while it runs, such as a language server, a REPL or a worker driven over a line protocol, needs the live process instead. `spawn` starts the command, yields a `SpawnedProcess` (a `Process` subclass) and returns the block's value:

```crystal
Cordon.spawn([exe, "--worker"], policy, input: :pipe, output: :pipe, error: :pipe) do |process|
  Supervisor.new(process).run
end
```

The redirects go to `Process.new` unchanged; `shell:` behaves as for `run`. There is deliberately no blockless form: the block is what guarantees the cleanup.

```mermaid
---
displayMode: compact
config:
  layout: elk
  themeVariables:
    fontSize: 12px
---
flowchart TD
    A["launch: argv + files<br/>raises before anything starts"] --> B{{"Process.new<br/>succeeds?"}}
    B -->|No| C[Delete files, re-raise]
    B -->|Yes| D[Yield the process]
    D -->|Returns| F[Clean up as ordinary code]
    D -->|Raises| E[Rescue into a variable] --> F
    D -->|"break / return"| G[ensure: clean up if not done]
    F --> H["Kill unless exited, wait, delete files"]
    G --> H
    H --> I[Re-raise the block's exception, or return its value]
```

**Cleanup.** However the block ends, the process is killed without a grace period if it is still running (the block was the place for a graceful shutdown), waited for, and the launch's files are deleted. Then any exception from the block is re-raised.

**Why not just `ensure`.** On Windows, waiting for a process inside an `ensure` clause while an exception is propagating can end the program with a fail-fast (`0xC0000409`); Adjutant, the project that asked for `spawn`, hit exactly this. So the block's exception is rescued into a variable and the cleanup runs as ordinary code. An `ensure` remains as a fallback for `break` and `return` from the block, which skip ordinary code but carry no exception. A flag is set before the ordinary cleanup starts, so a cleanup that itself raises is not repeated by the `ensure`.

**Waiting twice.** Crystal's `Process#wait` raises on a second call (on Unix, its notification channel is closed; on Windows, the handle is released). A block that waits for the exit status would then break the cleanup's own `wait`. `SpawnedProcess#wait` therefore returns the first status on later calls, and `waited?` tells the cleanup to skip the kill.

**Killing the yielded process ends the sandboxed command.** A caller can only signal the process it holds, which is the launcher:

Platform|Launcher holds               |Why killing it ends the command                                                                                                                                                                                                                                                                                                  
--------|-----------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------
macOS   |the command itself           |`sandbox-exec` replaces itself with the command: same process. What the command started ends too only with `kill_descendants: true` (see [Process groups on macOS](#process-groups-on-macos)).                                                                                                                                                                                                                                                                   
Linux   |bwrap, the command's ancestor|`--die-with-parent` makes the kernel kill bwrap's inner process, the PID namespace's init, when bwrap dies; every process in the namespace dies with it.                                                                                                                                                                         
Windows |`wxc-exec.exe`               |MXC assigns the child to a job object with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` before it runs. Killing `wxc-exec.exe` closes the job's last handle, which kills the whole tree. With stdout or stderr not a terminal, `wxc-exec` passes its own standard handles straight to the child, so the caller's pipes reach the command.

`--die-with-parent` is on for `run` and `spawn`, so a killed caller leaves no orphan behind either. `exec` omits it: there bwrap replaces the calling process, so its parent is the caller's parent (a shell, say), and a relaunched program would die whenever that exits. The kernel delivers the signal when the *thread* that started bwrap exits (`PR_SET_PDEATHSIG`), not the process. That is harmless in a default Crystal program; a multi-threaded caller whose spawning thread ends would take its sandbox with it.

A killed `wxc-exec.exe` skips MXC's own teardown, which covers its network proxy and denial capture. Cordon uses neither.

### Timeouts and cancellation (`Runner#run`)

A command that locks up, or that the user abandons, must be stoppable by the caller. `run` takes `timeout:` (a `Time::Span`) and `cancel:` (a `Cancellation`); either kills the command and returns the output so far, flagged by `Result#timed_out?` or `Result#cancelled?`. The unflagged `run` is unchanged: `timeout: nil` and `cancel: nil` wait as long as the command takes.

```mermaid
---
displayMode: compact
config:
  layout: elk
  themeVariables:
    fontSize: 12px
---
flowchart TD
    A{{"Token already<br/>cancelled?"}} -->|Yes| B["Return cancelled, exit code 130<br/>nothing launched"]
    A -->|No| C["launch, Process.new<br/>output into IO::Memory"]
    C --> D["Fiber: process.wait<br/>returns on exit and closed output"]
    D --> E{{"select: exited,<br/>timeout, or token?"}}
    E -->|Exited| F["Result with the real status"]
    E -->|"Timeout / token"| G["Kill the command<br/>and what it started"]
    G --> H{{"wait returns within<br/>OUTPUT_GRACE?"}}
    H -->|Yes| I["Result with the status the kill gave,<br/>flagged"]
    H -->|No| J["Result, exit code 137, flagged,<br/>descendants_remain"]
```

**Why `Process.new` with `IO::Memory`, as before, and not `:pipe`.** `Process#wait` closes the process's own pipes when it returns. Draining `:pipe` outputs in our own fibers while another fiber waits would race: output the child wrote just before exiting, and not yet read, would be lost. With an `IO` for `output:` and `error:`, Crystal copies the pipes in its own fibers and `wait` first waits for them, so it returns only once the process has exited *and* its output has closed. That is the mechanism `Process.run` uses, and the one already proven on all three platforms. It also means one `select` on the wait, the timer and the token covers both a command that runs on and one that has exited but whose output stays open.

**Why the wait is bounded after a kill.** On macOS, a process that left the command's group survives the kill (see [Process groups on macOS](#process-groups-on-macos)). If it keeps the output open, `wait` never returns, and `run` would hang in exactly the case the caller was trying to escape. So after the kill `run` waits `OUTPUT_GRACE` (2 seconds) and then abandons the wait: the fiber stays blocked until that process exits, which leaks a fiber and its two buffers, and the output so far is returned with `descendants_remain?` set. The flag is a detection, not a guarantee: a descendant that doesn't hold the output open isn't seen. Linux's PID namespace and Windows' job object end the whole tree, so the flag stays false there. The status of the killed command can't be collected in that case, so `exit_code` is `KILLED_EXIT_CODE` (137, what the kill gives on Unix).

**Why a `Cancellation` class and not a `Channel`.** A closed channel is the mechanism underneath (a `select` can wait on it, closing is idempotent, and it wakes every waiter at once), but the class gives callers a name, `cancel` and `cancelled?`, and keeps the mechanism free to change. It is created by the caller because the caller is the one who knows what interrupts it; the application's interrupt manager only has to call `cancel`.

**A token that is already cancelled starts nothing.** `run` returns before `launch`, so it neither creates launcher files nor reports an unavailable runner or a policy it can't express. The result is flagged `cancelled?` with exit code 130 (`NOT_STARTED_EXIT_CODE`), the code shells report for an interrupt.

**The CLI owns the signal handler, the library never does.** `Process.on_terminate` is process-global, so a library that installed one would take it from the application, and the spec runner's own. `cordon_main.cr` installs it for the `run` subcommand only, so `check` and `confirm` keep the default, which stops the program at once, and passes the token to `CLI.run`. `cordon run` prints the output, then a line saying what happened, and exits `124` for `--timeout` (as `timeout(1)` does) or `130` for an interrupt, whatever code the killed command had. The terminal's Ctrl-C doesn't reach the command itself: on macOS it runs in its own process group, and on Linux in bwrap's new session (`new_session`, on by default). The token is what stops it.

**stdin is closed.** `run` has always given the command a closed stdin (`Process.run`'s default), not an inherited one, and still does.

### Process groups on macOS

On Linux and Windows the sandbox ends everything the command started. On macOS nothing does: `sandbox-exec` becomes the command, and killing it leaves its children to `launchd`. So there Cordon can start the command in a process group of its own and signal the group. `SandboxExec#leaves_descendants?` says that the platform needs this; the other runners never use a group.

What a kill ends on macOS, measured under Cordon's own profile (macOS 27):

Process                                   |Kill the command|Kill its group
------------------------------------------|----------------|--------------
the command                               |ends            |ends
a background child                        |survives        |ends
an orphan (its parent has already exited) |survives        |ends
a process that called `setsid`            |survives        |survives

**When a group is used.** A command in its own group no longer receives the terminal's Ctrl-C, and is stopped if it reads from the terminal. A caller that Ctrl-C ends would then leave the command running. So a group is used only when the caller has taken charge of stopping the command: `run` with `timeout:` or `cancel:`, and `spawn` with `kill_descendants: true`. A plain `run` or `spawn` behaves as it would without this feature. The CLI's `run` always passes a token, which its own interrupt handler cancels.

**Starting one takes an extension of Crystal's internals.** `Process.new` has no option for it, and the parent can't do it afterwards: `setpgid(2)` fails once the child has called `exec`, which is before `Process.new` returns. Between fork and exec Crystal runs `Crystal::System::Process.try_replace`; `src/cordon/process_group.cr` extends that method to call `setpgid(0, 0)` first, when a flag on the current fiber asks for it. The flag is on the fiber because `Process.new` forks from the fiber that calls it, so processes started elsewhere at the same time are unaffected. The extension compiles into every program that uses Cordon and does nothing unless the flag is set.

**If Crystal changes that method,** the extension is left out at compile time (`ProcessGroup::SUPPORTED` is false) and a kill reaches the command only, with `descendants_remain?` reporting survivors that hold the output. A spec on `SUPPORTED` fails, so CI shows it. Once Crystal offers the option itself, use that and delete the extension.

**Signalling safely.** A group outlives its leader, which is what lets a kill reach the children of a command that has already exited. The kernel doesn't reuse a process ID while a group has that number, so if the command is gone but its ID is in use, the group has ended and the number is a stranger's: `ProcessGroup.signal` then does nothing. The command is also killed directly after its group, because it may have moved to another group.

**What escapes.** A process that calls `setsid` leaves the group. Listing the command's descendants just before the kill would catch one whose parent is still alive, but not a daemon, whose parent has exited; it would also need `libproc` bindings and race with new forks. It isn't done.

### Self-relaunch (`Cordon.relaunch`)

`Cordon.relaunch(policy)` lets a process sandbox *itself* rather than shelling out to a separate command — useful for a CLI or agent binary that wants to run its own later stages under Cordon without a wrapper script. It reconstructs its own invocation from `Process.executable_path` and `ARGV`, then calls `runner.exec` (see above) to replace itself inside the sandbox.

```mermaid
---
displayMode: compact
config:
  layout: elk
  themeVariables:
    fontSize: 12px
---
flowchart TD
    A[Process starts] --> B{{Relaunch depth\nbelow max?}}
    B -->|No, already sandboxed| C[Return — caller resumes]
    B -->|Yes| D[Merge in read-only\naccess to own executable]
    D --> E[Set depth env, +1]
    E --> F["runner.exec(self, ARGV)"]
    F --> G[Sandboxed process image\nreplaces this one]
```

Two things a caller must get right, both handled internally:

- **The binary itself must be readable inside the sandbox**, or the relaunched process can't even load. `relaunch` merges in a read-only grant for `Process.executable_path` automatically, on top of the caller's policy — the executable itself, deliberately *not* `File.dirname` of it. Since read access implies exec access (see [Exec scoping](#exec-scoping)), granting the directory would make every sibling binary exec-able inside the cordon; for a binary installed in something like `/usr/local/bin`, that is a large and silent widening the policy's author never asked for. The directory grant would not help with shared libraries either, which live in lib directories rather than beside the binary — even the relocatable `RPATH=$ORIGIN/../lib` layout puts them in a *sibling* of `bin`.
- **The binary's own dependencies are the caller's responsibility.** Each runner's baseline covers system libraries (`SYSTEM_RO_PATHS` on Linux; `/usr/lib`, `/System/Library`, and the dyld shared caches on macOS), and nothing beyond. A Crystal binary built on macOS links against Homebrew-supplied `pcre2`, `libgc`, and `libevent` under `/opt/homebrew/lib`, so self-relaunch from such a binary needs `Preset::Brew` merged into the policy. This failure mode is nastier than most: it happens after `execve(2)` has already replaced the process image, so it surfaces as a dyld/ld.so error or a signal-kill rather than a `Cordon::Error`.
- **Re-entrancy.** Without a guard, the relaunched process would run the same `relaunch` call again and loop forever. This is solved with a small integer counter passed through an env var (`CORDON_RELAUNCH_DEPTH` by default) rather than a boolean flag — `relaunch` refuses (returns without exec'ing) once the counter reaches `max_depth` (default `1`). A counter was chosen over a boolean because it also catches accidental double-relaunch (e.g. two libraries in the same process both calling `relaunch`) without needing extra bookkeeping, at no extra cost over a boolean.

**This guard is a re-entrancy check, not a security boundary**, and the code and README are explicit about that. Its only job is to stop the sandboxed copy from calling `relaunch` again; it is not designed to resist a hostile process tampering with its own environment. Anything already able to set env vars for the process *before* Cordon ever runs — i.e. before the first, real sandboxing hop happens — could set the depth var and skip relaunch entirely. But that capability is equivalent to just invoking the unsandboxed binary directly, which is already outside anything `relaunch` (or Cordon generally) claims to prevent. All actual containment comes from the sandbox applied on that first hop, before any untrusted code has executed. Don't upgrade this to a token-based or otherwise "harder to spoof" scheme under the assumption that it closes a real gap — it wouldn't; the trust boundary is upstream of where this guard runs.

`runner` is an injectable parameter on `relaunch` (defaults to `nil`, meaning `Cordon.runner`, looked up only once a relaunch is due) purely so it's unit-testable — a real call never returns, so specs use a fake `Runner` subclass that records the `exec` call instead of performing it. See `spec/cordon_spec.cr`.

### Exec scoping

Neither runner grants a sandboxed process the ability to exec arbitrary system binaries by default. This wasn't always true, and is worth understanding as a deliberate, load-bearing design decision rather than an incidental default — it was a real bug, found via a user integrating Cordon into a project and noticing `ruby` ran successfully inside the sandbox despite no Ruby preset being enabled.

**The bug.** Earlier versions of both runners granted broad, unconditional exec permission as part of their baseline setup: `SandboxExec::BASELINE` contained an unscoped `(allow process-exec)` (and `process-exec-interpreter`), and `Bwrap::SYSTEM_RO_PATHS` unconditionally bind-mounted `/usr/bin`, `/bin`, `/usr/sbin`, and `/sbin`. Both meant a policy that granted nothing beyond, say, a single workspace directory could still exec `/usr/bin/ruby`, `/opt/homebrew/bin/python3`, or any other binary reachable on the system — "readable" and "exec-able" were never actually coupled the way a caller would reasonably assume, on either platform, for structurally different reasons:

- **macOS (SBPL).** Seatbelt does not cross-reference `file-read*` and `process-exec` permissions. `(deny default)` does not implicitly couple "readable" with "executable" — they're independent grants, and an unscoped `(allow process-exec)` bypasses every path restriction elsewhere in the profile.
- **Linux (bwrap).** The mount namespace has no permission model distinct from "visible" at all. Anything bind-mounted is simultaneously readable and exec-able; there's no bwrap-level equivalent of SBPL's separate `process-exec` rule to omit in the first place — the fix here is about *what gets mounted*, not a separate permission to withhold.

**The fix, symmetric across both runners.** Exec access derives from read access, scoped to exactly:

1. whatever the policy's own `read_only_paths` / `read_write_paths` / `tmpfs_paths` already grant;
2. nothing else. Standard system directories (`/bin`, `/usr/bin`, etc.) are not exec-able by default on either platform — see [`Preset::System`](#presetsystem) below for the opt-in escape hatch.

**No exception for the target command.** Cordon briefly granted the command's own resolved binary path unconditionally, on the reasoning that "run one binary against an otherwise-empty policy" shouldn't need extra ceremony. That was wrong, and was removed in v0.6.0. The policy defines the perimeter; commands are meant to run *within* it. Admitting a binary because it was the one named inverts that — and under the motivating threat model (a user defines a perimeter, then lets an LLM or other untrusted party choose commands to run inside it) the command string is precisely what the untrusted side controls, so the exception would have let the sandboxed side nominate its own escape. Naming a binary is not authority to run it.

**What that looks like at runtime.** Both platforms refuse, with different messages, because the mechanisms differ:

Platform|Message                                                           |Why                                                                                  
--------|------------------------------------------------------------------|-------------------------------------------------------------------------------------
macOS   |`sandbox-exec: execvp() of 'ruby' failed: Operation not permitted`|The profile has no `process-exec` rule covering the path; Seatbelt returns EPERM.    
Linux   |`bwrap: execvp /usr/bin/wc: No such file or directory`            |The path was never bind-mounted, so inside the namespace it genuinely does not exist.

The Linux message is indistinguishable from a mistyped command name, and there is no way to tell them apart from bwrap's side. Cordon deliberately does not add a pre-flight "is this command covered?" check to improve on it: that would mean a second implementation of the coverage rule, living outside the sandbox and free to drift from what the sandbox actually enforces, in exchange for a better error string. Callers parsing runner output should treat both shapes as "command is outside the cordon".

**Removed along with the exception.** The `Runner` base class briefly carried two shared helpers — `covers?` (a boundary-safe subpath check) and `locate_command` (PATH lookup for bare command names) — plus `SandboxExec#resolve_command_path`. All three existed solely to implement the target-command grant, and all three lost their last caller when it was removed. They were deleted rather than left dangling; recover them from git history if a future runner needs the same primitives.

A consequence worth noting: `SandboxExec#generate_profile` takes only a `Policy` again (it briefly required `command` as a second argument). The generated profile no longer varies by command at all, which means `cordon inspect` prints exactly what will be enforced, with no placeholder command and nothing command-dependent left out of the preview.

### The environment

The sandboxed command never inherits the parent's environment. On every platform it starts with the same three steps:

1. The runner's `DEFAULT_ENV_PASSTHROUGH` set, copied from the parent where defined.
2. `policy.env` on top, replacing a passthrough variable of the same name.
3. `policy.unset_env` removed, whether the variable came from step 1 or step 2.

Platform|Passthrough set                                                                        |How it is applied                                              
--------|---------------------------------------------------------------------------------------|---------------------------------------------------------------
Linux   |`PATH TERM LANG LC_ALL LANGUAGE TZ`                                                    |`--clearenv`, then `--setenv` and `--unsetenv` flags on `bwrap`
macOS   |`PATH TERM LANG LC_ALL LANGUAGE TZ PWD`                                                |`sandbox-exec` is started with exactly this environment        
Windows |`PATH PATHEXT SystemRoot SystemDrive windir ComSpec TEMP TMP LOCALAPPDATA PSModulePath`|`process.env` in MXC's config; names compare case-insensitively

SBPL has no environment rules, so on macOS the environment is set on `sandbox-exec` itself, which hands it unchanged to the command it execs. `SandboxExec#launch` puts it in `Launch#env`, and the base class passes it to `Process.run`, `Process.new` or `Process.exec` with `clear_env: true`. A nil `Launch#env`, as on Linux and Windows, means the platform tool sets the command's environment itself and the launcher inherits the parent's as before.

`unset_env` stays useful under clear-by-default because it reaches the passthrough set: `unset_env: ["TZ"]` gives the command no `TZ` even when the parent has one.

**`PWD` on macOS.** When the working directory isn't granted, Seatbelt makes `getcwd(3)` fail with `EPERM`. Every Crystal program looks up its working directory at start-up (`Process::INITIAL_PWD`, for relative paths in backtraces); `Dir.current` uses `$PWD` when it names the same directory as `.`, and calls `getcwd` only otherwise. Before Crystal 1.22.3, `INITIAL_PWD` rescued only `File::NotFoundError`, so without `PWD` a Crystal program started from an ungranted directory died before `main`, and failed again while printing the error (`Thread#execution_context cannot be nil`). From 1.22.3 it rescues `File::Error`, as [crystal-lang/crystal#17695](https://github.com/crystal-lang/crystal/issues/17695) proposed, and such a program starts. Passing `PWD` tells the program the path of a directory it cannot read; that path was only weakly hidden, since `BASELINE` lets it `stat` any path it can name. Linux needs no `PWD`, because `getcwd` works inside bwrap's mount namespace. When the policy sets `working_dir`, the macOS runner sets `PWD` to it instead, so it names the directory the command actually starts in. Keep the passthrough: a binary keeps the runtime it was built with, so a program built before 1.22.3 still dies without `PWD`, and a policy that `unset_env`s `PWD` breaks it when it is started from an ungranted directory.

Two omissions from the Unix passthrough sets are deliberate. `HOME` is left out, as Linux always has; tools fall back to the user database or to defaults of their own. `TMPDIR` is left out because on macOS it names the per-user temporary folder that every application shares, which the policy does not grant. A caller wanting temporary files gives the sandbox its own directory: grant it read-write and set `TMPDIR` in `policy.env`.

**Verified on macOS** (October 2026): a Crystal project's full spec suite (210 examples) passed under `sandbox-exec` when started with only the passthrough set plus four variables from the caller (`env -i`), so the set is enough for a compile, link and test run.

### Toolchain variables

The environment is cleared, so a toolchain sees only the passthrough set. The question for each toolchain is which of its variables the sandbox needs, and a variable falls into one of three classes:

1. **Key and door.** The value names a path, as `GEM_HOME`, `GEM_PATH`, `VIRTUAL_ENV`, `PYTHONPATH` and `PKG_CONFIG_PATH` do. The variable is useless unless the policy also grants the path, so only a preset that reads the caller's value, grants it and sets it together can carry one. A passthrough list cannot, because it has no grant to go with the value. `Preset::Crystal`'s `PATH` does this, and `Preset::Ruby.for_executable` does for `GEM_HOME` and `GEM_PATH`.
2. **Behaviour knobs.** The value names no path: `PYTHONUTF8`, `PYTHONHASHSEED`, `CRYSTAL_OPTS`, `CRYSTAL_WORKERS`. They are the caller's choice and arrive with `--env` or `policy.env`.
3. **Never passed automatically.** `RUBYOPT` and `RUBYLIB` inject code into the interpreter, and a wrong `PYTHONHOME` breaks Python.

**Ruby** (verified on Ruby 3.3.6 with RubyGems 3.5.22, started with `env -i` and only `PATH`). It runs without any variable: `Dir.home` falls back to the user database, and the default gem directory comes from the binary's location. The same holds on macOS under `sandbox-exec` (verified November 2026 with Ruby 4.0.6, no `HOME` passed): `Dir.home` named the real home directory and `Gem.path` listed both the user directory and the install's own. Gems elsewhere need `GEM_HOME` and `GEM_PATH`. chruby sets `RUBY_ROOT`, `RUBY_ENGINE`, `RUBY_VERSION` and `GEM_ROOT` as well, but they are its own bookkeeping, for undoing a switch: Ruby ignored them when they held wrong values. Its `GEM_HOME` is `~/.gem/$RUBY_ENGINE/$RUBY_VERSION`, with the full version (`3.3.6`), where RubyGems' own default user directory uses the API version (`3.3.0`), so chruby's gems stay invisible without the variable even when `~/.gem` is granted. RubyGems uses `~/.gem` as the user directory only if it exists and otherwise `~/.local/share/gem` (`Gem.user_dir`), so `Preset::Ruby.user_gem_dirs` grants whichever exist. A missing directory must not be granted: `Policy#read_only` compiles to a strict `--ro-bind`, which makes bwrap fail. For the same reason `for_executable` sets `GEM_HOME` for a directory that doesn't exist yet, as a fresh chruby install has none until the first `gem install`, but grants it only once it exists.

**Python** (verified on Python 3.13 the same way). It runs without any variable: the user site resolves through the user database, and it sets its own UTF-8 mode. A virtualenv's interpreter finds its base through `pyvenv.cfg`, with no `VIRTUAL_ENV`, but only when it is the interpreter that runs. `PATH` is passed through, so `python3` is the venv's only if the caller's shell activated it. `for_venv` therefore does what `activate` does: it sets `VIRTUAL_ENV` and puts the venv's executables directory first on `PATH`, ahead of `path_env`, which defaults to the caller's. `PYTHONHOME` and `PYTHONPATH` are never passed: a wrong `PYTHONHOME` breaks the interpreter, and `PYTHONPATH` names paths the policy would have to grant.

**Crystal** (from the 1.22.0 sources and `crystal env` under `env -i`). The standard library and library paths, `CRYSTAL_PATH` and `CRYSTAL_LIBRARY_PATH`, resolve relative to the compiler binary, so only the cache directory changes, which `Preset::Crystal` sets. The compiler also reads `CRYSTAL_OPTS`, `CRYSTAL_WORKERS`, `CC` and `CRYSTAL_LOAD_DEBUG_INFO`, and shards reads `SHARDS_OPTS`, `SHARDS_INSTALL_PATH` and `SHARDS_BIN_PATH`; all are optional knobs.

**`PKG_CONFIG_PATH` on macOS** (verified November 2026 on Apple Silicon, with Homebrew's Crystal 1.22.3 and an OpenSSL that `pkg-config` finds on its own). Homebrew's `crystal` is a compiled binary here, not the wrapper script that older formulae used to set `PKG_CONFIG_PATH`. A program that links `libssl` and `libcrypto` built and ran under Cordon with `--add brew --add system --crystal-cache`, and unsandboxed with a cleared environment, so nothing is passed. The compiler finds the libraries by running `pkg-config` in a macro, and `LibCrypto::OPENSSL_VERSION` reads `0.0.0` when that finds nothing, which tells a silent fallback from a real find. A caller whose own shell sets `PKG_CONFIG_PATH` for a keg-only library passes it with `--env`; `Preset::Brew` already grants the whole prefix, so no grant is missing. Not exercised: a machine whose only OpenSSL is keg-only.

**`LD_LIBRARY_PATH` with Linuxbrew's Crystal** (verified November 2026 on aarch64 Linux, Linuxbrew's Crystal 1.22.1 and bdw-gc 8.2.12). A program that Linuxbrew's `crystal` builds lists `libgc.so.1` as a needed library and has no `RPATH` or `RUNPATH`; the library lives only in `/home/linuxbrew/.linuxbrew/lib` and `ldconfig` does not know it. Run unsandboxed with a cleared environment it fails with `error while loading shared libraries: libgc.so.1`, and with `LD_LIBRARY_PATH` set to that directory it runs. Under Cordon the result is the same, with `--add brew` alone failing and `--add brew --env LD_LIBRARY_PATH=/home/linuxbrew/.linuxbrew/lib` running. So the failure is the cleared environment, not a missing grant. The value names a path, which makes it a key-and-door pair like the others, but `LD_LIBRARY_PATH` redirects what every program in the sandbox loads, so no preset sets it and the caller passes it with `--env`. The official tarball builds do not need it: their `libgc.a` is linked statically (checked on the 1.22.0 bundled tarball). This is an exception to "Crystal runs without any variable", which holds for the compiler and for programs built with a system or bundled Crystal.

### `Preset::System`

The opt-in escape hatch for the exec-scoping restriction above. `Preset::System::MACOS` / `::LINUX` grant read-only (and therefore exec-eligible) access to `/bin` and `/usr/bin` — deliberately excluding `/usr/sbin` and `/sbin` (system administration tools a sandboxed, untrusted process has no ordinary reason to reach; add them to your own policy with `read_only` if you specifically need one). Wired into the CLI as `--add system`, following the same `KNOWN_PRESETS` / `resolve_preset` pattern as `brew` (see [Adding a new preset](#adding-a-new-preset)).

One platform asymmetry worth knowing: `Bwrap::SYSTEM_RO_PATHS` (the always-on library paths, still granted unconditionally — see below) uses `--ro-bind-try`, which silently skips a path that doesn't exist on a given distro. `Policy#read_only`, and therefore `Preset::System::LINUX`, always compiles to a strict `--ro-bind`, which fails hard if the path is absent. `/bin` and `/usr/bin` are present — as real directories or as usrmerge symlinks to each other — on essentially every mainstream distro capable of running bwrap at all, so this is a theoretical rather than practical concern in normal use, but an unusual or minimal image lacking one of them would surface as a clear bwrap invocation error rather than a silent skip.

### `Preset::SystemDev`

The development counterpart of `Preset::System`: read-only access to what the operating system's own compiler needs besides its binaries. `Preset::System` grants `/bin` and `/usr/bin`, where `gcc` and `cc` live, but a compiler also runs helper programs, reads headers and, on macOS, an SDK, none of which `System` covers. Wired into the CLI as `--add system-dev`. It is separate from `Preset::Cuda` because compiling C needs it with or without a GPU, and because a future ROCm preset needs a host compiler too.

**Linux** grants `/etc/alternatives` (how `cc` and `c++` resolve on Debian-family systems), `/usr/libexec/gcc` (`cc1plus`, `collect2`) and `/usr/include` (C and C++ headers), skipping any that do not exist, since a `read_only` path compiles to a strict `--ro-bind` that fails when the path is absent. `/usr/lib`, which holds GCC's runtime libraries and `crtbegin.o`, is already mounted by the runner. On the aarch64 host with GCC 15 that `nvcc` was probed on, `cc1plus` is `/usr/libexec/gcc/aarch64-linux-gnu/15/cc1plus`. Without a grant for it, `nvcc` fails with `cannot execute 'cc1plus'`. The probe granted `/usr/libexec` and `/usr/include` together and the build and run then passed; the preset grants the narrower `/usr/libexec/gcc`, which has not been run on its own. `/etc/alternatives` was not needed by `nvcc`, which calls `gcc` directly; it is granted because `Preset::Crystal` grants it for `cc`.

**macOS** asks `xcode-select -p` and `xcrun --show-sdk-path`, outside the sandbox, on every call, as `Preset::Crystal` does, and raises `PolicyError` when the developer tools are not installed. It grants the bundle containing the active developer directory (`/Applications/Xcode.app` for `/Applications/Xcode.app/Contents/Developer`; the directory itself for the Command Line Tools), the SDK when it lies outside that, and `/Library/Preferences/com.apple.dt.Xcode.plist`. Granting only `Contents/Developer` fails: `dyld` cannot load `DVTSystemPrerequisites.framework` from `Contents/SharedFrameworks`, so the whole bundle is granted. With the bundle granted, `xcodebuild` then reported `You have not agreed to the Xcode license agreements` although the licence is accepted for the user; granting the plist removed the message. Verified with Xcode 27 on Apple silicon (macOS 27.2.1). Not verified: a machine with only the Command Line Tools, which may not need the plist.

`Preset::Crystal` carries its own toolchain grants and does not use this preset. They differ: Crystal only links, so it needs no headers, and it sets `PATH` and `SDKROOT`, which this preset does not.

Not included: the Metal toolchain (below), and any environment variable.

### Linux: the Bwrap runner

`Cordon::Bwrap` translates a `Policy` into a `bwrap` flag list via `build_argv`. The key conceptual difference from the macOS approach: instead of evaluating path-based rules at access time, bwrap constructs a fresh **mount namespace** — a new view of the filesystem assembled entirely from explicit bind mounts. Anything not bound simply does not exist inside the sandbox.

**Environment.** bwrap passes the parent's full environment to the child by default. Cordon uses `--clearenv`, then `--setenv` for the passthrough set and `policy.env`, then `--unsetenv` for `policy.unset_env`; see [The environment](#the-environment).

**Filesystem.** A set of system library paths (`/usr/lib`, `/lib`, `/usr/share/locale`, etc. — see `SYSTEM_RO_PATHS`) is bound read-only with `--ro-bind-try`, which silently skips any path that doesn't exist on the current distro. Binary directories (`/usr/bin`, `/bin`, `/usr/sbin`, `/sbin`) are deliberately **not** part of this always-on set — see [Exec scoping](#exec-scoping) above. Policy `read_only_paths` use `--ro-bind` (hard error if absent) and `read_write_paths` use `--bind`. `tmpfs_paths` use `--tmpfs`, which mounts a fresh in-memory filesystem at that path — nothing written there is visible on the host or persisted after the process exits.

**Network.** `--unshare-net` creates a new network namespace with no NICs. Only loopback (`127.0.0.1`) exists inside. When `allow_network` is true, the flag is omitted and `/etc/resolv.conf` plus TLS certificate paths are bound read-only so DNS and HTTPS work.

**Process isolation.** `--unshare-pid` creates a new PID namespace; the sandboxed process sees itself as PID 1 and cannot observe host processes. `--die-with-parent` (not for `exec`) kills the sandbox when the process that started bwrap dies; see [Spawning](#spawning-runnerspawn--cordonspawn). `--new-session` calls `setsid()`, detaching from the controlling terminal.

**No root required.** bwrap uses unprivileged Linux user namespaces. Some hardened kernels disable these (`kernel.unprivileged_userns_clone=0`, common on older Debian derivatives). Ubuntu 23.10+ additionally restricts them via AppArmor (`kernel.apparmor_restrict_unprivileged_userns=1`). See [Known limitations](#known-limitations) for remediation options. Call `available?` before use and surface a clear error if it returns false.

`build_argv` is public so callers can inspect or log the full command without executing it. The `inspect` subcommand in the CLI uses this.

### macOS: the SandboxExec runner

`Cordon::SandboxExec` translates a `Policy` into an **SBPL profile file** and invokes `sandbox-exec -f <profile> -- command`. SBPL (Sandbox Profile Language) is a Scheme-like DSL evaluated by Apple's Seatbelt framework — a MACF (Mandatory Access Control Framework) kernel module that hooks every syscall and evaluates it against the loaded policy.

**Profile generation.** `generate_profile` builds an SBPL string with `(deny default)` as the baseline, then adds explicit `(allow ...)` rules from the policy. The structure:

```scheme
(version 1)
(deny default)

; BASELINE — minimum for any process to start
(allow process-fork)
(allow mach-lookup)    ; required by dyld and system frameworks
(allow sysctl-read)    ; read by libc on startup
(allow file-read* ...)  ; dyld, /usr/lib, /System/Library, basic devices
(allow file-read-metadata)
(allow file-read-data (literal "/"))  ; root path resolution

; POLICY — derived from Cordon::Policy
(allow file-read* (subpath "/your/ro/path"))
(allow file-read* file-write* (subpath "/your/rw/path"))

; EXEC — scoped to exactly the paths granted above, and nothing else.
; NOT unconditional, and no exception for the command being run —
; see "Exec scoping". Omitted entirely when the policy grants no paths.
(allow process-exec process-exec-interpreter
  (subpath "/your/ro/path")
  (subpath "/your/rw/path"))

; NETWORK — only if allow_network = true
(allow network-outbound)
(allow network-inbound)
(allow network-bind)
(allow file-read* (subpath "/private/etc/ssl"))  ; TLS config and CA bundle
```

**Network and TLS files.** A network grant is useless for HTTPS if the process can't read its TLS configuration, so both runners grant the system TLS directory alongside network access, and only then. On Linux, `build_argv` binds `/etc/ssl` and `/etc/ca-certificates`. On macOS, `generate_profile` grants `/private/etc/ssl`, which holds LibreSSL's `openssl.cnf`, `cert.pem`, and `certs/`. Without it, Apple's `/usr/bin/curl` fails at startup with `Auto configuration failed`, before opening a socket. `/etc` is a symlink to `/private/etc`, but `/private/etc/ssl` is a real directory, and a live test on macOS confirmed the resolved subpath alone is enough, with no `/etc/ssl` literal: both a default `curl` request and one forcing `--cacert /etc/ssl/cert.pem` succeeded.

Apple's `curl` validates certificates through SecureTransport and the keychain (reached via `trustd` over Mach IPC, already covered by `BASELINE`), so for that binary only the config load needs the grant. Tools linked against OpenSSL or LibreSSL directly, such as Ruby's `openssl` extension or Python's `ssl` module, read `cert.pem` itself, which is why the grant covers the whole directory.

`generate_profile` is public for the same reason as `build_argv` on the Linux runner — inspection and testing without execution.

**The BASELINE.** `(deny default)` blocks everything, including things most processes take for granted: dynamic linking, Mach IPC, basic sysctl reads. The `BASELINE` constant in `SandboxExec` is the minimum set of permissions for a process to start and link at all — notably, this no longer includes `process-exec`/`process-exec-interpreter`, which are scoped per-profile instead (see [Exec scoping](#exec-scoping) above). In practice, some commands need additional Mach service lookups beyond the baseline. See the [Debugging — macOS](#macos-1) section for how to identify and add missing permissions.

**Crystal's thread semaphores.** From Crystal 1.22, every thread of a Crystal program on macOS creates a named POSIX semaphore, `/CRYSTAL/<thread id>`, with `O_CREAT | O_EXCL`, and unlinks it at once; macOS has no unnamed semaphores, which Crystal uses on Linux. The main thread does this at startup, so a Crystal 1.22 program denied it never reaches `main`. Crystal's runtime then spins at full CPU instead of reporting the error ([crystal-lang/crystal#17685](https://github.com/crystal-lang/crystal/issues/17685)), and Seatbelt logs nothing. The `BASELINE` therefore grants `ipc-posix-sem-create` and `ipc-posix-sem-unlink` for names under `/CRYSTAL/`, and nothing more. Seatbelt treats `sem_open` with `O_CREAT | O_EXCL` as a create, so opening an existing semaphore (`ipc-posix-sem-open`) stays denied, and a sandboxed process cannot post to or wait on another program's semaphores.

This is a language-specific rule in an otherwise language-neutral baseline, deliberately. `Cordon.relaunch` runs the caller's own Crystal binary in the sandbox, so every Cordon user on macOS needs it, and a `Policy` has no field for IPC rules that a preset could carry. The rule stays for as long as Cordon supports programs built with Crystal 1.22 or later: a fix for #17685 turns the hang into an error, not into a program that runs. `spec/cordon/macos_sandbox_exec_spec.cr` builds and runs a small Crystal program under `SandboxExec`; it can only catch a regression when the spec itself is built with Crystal 1.22 or later. The weekly `Canary` workflow (`.github/workflows/canary.yml`) runs `scripts/probe-crystal-semaphores.sh` against Crystal's latest release and nightly, and fails only when a Crystal program without the rule runs, because Crystal no longer uses named semaphores. A program that hangs (`stalls`) or reports `sem_open: Operation not permitted` (`errors`) passes, since both mean the rule is needed. Crystal 1.22.1 fixes #17685: `Crystal.init_runtime` now creates the main thread, and so its semaphore, before initialising `Crystal::Once`, so a denial raises instead of hanging in `Once`'s spin lock (confirmed from the source; the canary first ran it on 1.22.3). The rule stays, as above. GitHub sends a scheduled workflow's failure notifications to whoever last edited its `cron` line, and disables the schedule after 60 days without repository activity.

**IPC rules name objects with `ipc-posix-name`.** In SBPL, `literal` and `subpath` match file paths only, so an IPC rule written with them never applies, and nothing reports it. `BASELINE`'s notification-center rule, `(allow ipc-posix-shm-read-data (ipc-posix-name "apple.shm.notification_center"))`, is the example: written with `literal`, it left a dozen denials per run in the log. Test an IPC rule against the deny log before trusting it.

**Symlinks in BASELINE rules.** Seatbelt matches `subpath`/`literal` rules against the path the kernel resolves to, *after* following symlinks — not the string the process opened. Any baseline grant for a path that is a symlink on macOS must therefore name the resolved target, and usually both ends of the chain: a deny at symlink traversal fires before the target rule is ever evaluated. This is why `/etc/resolv.conf` and `/private/var/run/resolv.conf` both appear in BASELINE, and it is the same reason the timezone database needs its own rule despite living at `/usr/share/zoneinfo`:

```
/usr/share/zoneinfo
  -> /var/db/timezone/zoneinfo
  -> /var/db/timezone/tz/<VERSION>/zoneinfo
  -> /private/var/db/timezone/tz/<VERSION>/zoneinfo   <- what Seatbelt matches
```

The `(subpath "/usr/share")` grant does not reach it, and `<VERSION>` is Apple's tzdata release (e.g. `2026c.1.0`), which changes with system updates. The grant is therefore on `/private/var/db/timezone` as a whole — the narrowest rule that is both correct and stable across updates, and it picks up the sibling `icutz` ICU blob that Foundation-linked processes read. `/etc/localtime` (and its `/private/etc` form) is granted separately as the entry point libc uses to find the *local* zone.

Note the contrast with Linux: `/usr/share/zoneinfo` is a real directory there, so `SYSTEM_RO_PATHS` binds it directly with no equivalent problem. `/usr/share/locale` is a real directory on both platforms, and on macOS is already covered by the `/usr/share` subpath grant.

When a denial is suspected, `readlink` the path before writing a rule for it, and confirm against the live Seatbelt deny log (see [Debugging — macOS](#macos-1)) rather than the path the process asked for.

**Tempfile lifecycle.** `sandbox-exec` reads the profile from a file path passed via `-f`. The file must exist for the duration of the child process. Cordon creates a tempfile with `File.tempfile`, writes the profile, flushes, runs the command, and cleans up in an `ensure` block:

```crystal
profile_file = File.tempfile("sbx_", ".sb")
begin
  profile_file.print(generate_profile(policy))
  profile_file.flush
  execute([BINARY, "-f", profile_file.path, "--"] + command)
ensure
  profile_file.close
  File.delete(profile_file.path) rescue nil
end
```

Note: the block form of `File.tempfile` returns `File`, not the block's return value, so it cannot be used here — the return type would fail to satisfy `: Result`.

**Path expansion.** All paths in the policy are resolved via `#resolve_path` before being written to the SBPL profile — `File.realpath` first, falling back to `File.expand_path` for a path that doesn't exist yet (legitimate for `read_write_paths` the sandboxed process will create). SBPL matches resolved, symlink-free paths, not the literal string a caller wrote — see [Symlinks in BASELINE rules](#macos-the-sandboxexec-runner) above.

**Working directory.** SBPL cannot change directory, so `SandboxExec` starts `sandbox-exec` in `policy.working_dir` itself (`Launch#chdir`, passed to `Process` as `chdir:`), and the command inherits it. As on Linux and Windows, `working_dir` grants nothing: a path list must cover it, or the command starts in a directory it cannot read.

**tmpfs.** macOS does not support mounting tmpfs at arbitrary paths. `tmpfs_paths` on macOS grant RW access to the specified path on the real filesystem instead. For true scratch isolation, pass a path created with `Dir.tempdir` and clean it up after the process exits.

**Deprecation.** `sandbox-exec` has been marked deprecated in macOS SDK headers since 10.8 but remains functional through current releases. The intended replacement (App Sandbox) requires code signing and an app bundle — unsuitable for a general command wrapper. Chromium and Firefox both depend on `sandbox-exec` for their renderer sandbox on macOS. Treat it as deprecated-but-stable, with the caveat that a future macOS release could remove it without a public CLI alternative.

### Windows: the Mxc runner

`Cordon::Mxc` (`src/cordon/windows_mxc.cr`) is the Windows runner: `Cordon.platform_runners` returns it on Windows, and `cordon inspect --platform windows` prints its MXC config. This section records the design and the evidence behind it.

**Why not an AppContainer shim of our own.** Windows access control is identity-based: a file's ACL says which identities may touch it. The classic ways to confine a process (a restricted token, a dedicated user, an AppContainer) therefore all need ACL entries added to every granted path before the run and removed after it. That makes the runner stateful: concurrent runs can revoke each other's entries, crashes leave residue, and network blocking by firewall rule needs admin rights. OpenAI's Codex sandbox and Anthropic's `srt-win.exe` both carry this machinery.

**What changed: PSEC.** Recent Windows 11 builds add `CreateProcessSecurityEnvironment` (PSEC), which attaches a filesystem, network and UI policy to the process itself — the same shape as Seatbelt and bwrap. Microsoft's MXC project wraps it in a CLI, `wxc-exec.exe`, which takes a JSON policy. MXC calls PSEC "tier 1" (reported as `base-container`); on hosts without PSEC it falls back to AppContainer plus ACL edits ("tier 3").

**Decision: tier 1 only.** `Cordon::Mxc` will set `fallback.allowDaclMutation: false`, so a run fails rather than modifying host ACLs. This keeps the promise every other runner makes — the host is untouched after a run — and matches Codex, which also accepts only tier 1. A tier-3 opt-in can follow if users need older builds ([#42](https://github.com/ModelArmy/cordon.cr/issues/42)).

**Invocation.** One `wxc-exec.exe --config-base64 <json>` per run, so no temporary files. Each run gets a fresh `containerId` (`cordon-<random>`), which gives it its own AppContainer SID: concurrent runs cannot use each other's grants.

**Policy mapping.**

Policy field      |MXC config                             |Notes                                                                                                                                                                                                                                                                                     
------------------|---------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------
`read_only_paths` |`filesystem.readonlyPaths`             |                                                                                                                                                                                                                                                                                          
`read_write_paths`|`filesystem.readwritePaths`            |                                                                                                                                                                                                                                                                                          
`tmpfs_paths`     |—                                      |No equivalent. Raise `PolicyError` until designed ([#37](https://github.com/ModelArmy/cordon.cr/issues/37)).                                                                                                                                                                              
`allow_network`   |`network.egress.default` `allow`/`deny`|Blocks DNS and direct IP alike. Cordon sends no `ingress` section, so inbound and host-loopback traffic stay denied.                                                                                                                                                                      
`env`, `unset_env`|`process.env`                          |MXC does not inherit the host environment; Cordon passes an explicit set, as `Bwrap` does. Names compare case-insensitively. `SystemRoot` and `LOCALAPPDATA` must be present, or Windows refuses to start the process (error 203); `run` raises `PolicyError` if `unset_env` removes them.
`working_dir`     |`process.cwd`                          |No implicit grant: the directory must lie inside a granted path, as with `Bwrap`.                                                                                                                                                                                                         
`new_session`     |— (always)                             |MXC runs the child in a kill-on-close job object.                                                                                                                                                                                                                                         
—                 |`ui.disable: false`                    |Required: with UI disabled PowerShell fails at startup (`STATUS_DLL_INIT_FAILED`). Clipboard and input injection stay blocked.                                                                                                                                                            

**Locating `wxc-exec.exe`.** First match wins: an explicit path given to the runner; the `CORDON_WXC_EXEC` environment variable; the per-user install folder `%LOCALAPPDATA%\cordon\mxc\<version>\`; the all-users folder `%ProgramFiles%\cordon\mxc\<version>\`; `PATH`; a global npm install (`%APPDATA%\npm\node_modules\@microsoft\mxc-sdk\bin\<arch>\`). Cordon pins the MXC version it is tested against and the exact config contract it emits (`Mxc::MXC_VERSION`, `Mxc::SCHEMA_VERSION`), because MXC's schema has changed between releases ([#41](https://github.com/ModelArmy/cordon.cr/issues/41)); the two install folders are versioned so an upgrade can sit beside the old one.

**Installing MXC.** `scripts/check-windows.ps1 -Install` downloads the pinned `@microsoft/mxc-sdk` tarball from the npm registry, checks its SHA-512 against the hash pinned in the script, copies `bin\<arch>\` to the per-user folder (or, with `-AllUsers` from an elevated session, the all-users folder), checks that `wxc-exec.exe` carries a valid Microsoft signature, then runs the support check. Bumping MXC is described below. Old versions stay installed until the user opts in with `-Prune`, which deletes versions older than the script's own, and only after the check passes with the current one: a newer folder may belong to another app built on a newer Cordon, and the old one is the fallback if the new one fails. It deletes with `[IO.Directory]::Delete` rather than `Remove-Item -Recurse`, which in Windows PowerShell 5.1 can follow a junction out of the folder; folders whose names don't parse as versions, links, and `-InstallDir` folders are never pruned.

**MXC 1.0.0.** Cordon moved from MXC 0.8.0 (schema `0.6.0-alpha`) to 1.0.0 (contract `1.0.0`) in October 2026; 1.0.0 rejects configs declaring anything older than `0.9.0-alpha`. Only the network section changed shape: `defaultPolicy` and `enforcementMode` gave way to directional `egress` and `ingress` rules, always enforced through AppContainer capabilities. MXC's source shows `egress.default: allow` grants the same single capability (`internetClient`) that `defaultPolicy: allow` did, and an absent `ingress` grants none, so enforcement is unchanged. A supplied `process.env` is now used verbatim even when empty, where 0.8.0 treated an empty list as "use the default environment"; Cordon never sends an empty list, because `REQUIRED_ENV` is always present. `--config-base64`, `--probe` and the `base-container` tier name are unchanged.

**Bumping MXC.**

1. Read the new version's publish date and `dist.integrity` (SHA-512) from the npm registry: `curl https://registry.npmjs.org/@microsoft%2fmxc-sdk`.
2. In a clone of `https://github.com/microsoft/mxc`, diff `schemas/stable/` for the fields Cordon emits, and read `schemas/schema-version.json` for the oldest contract the new version accepts.
3. Update `Mxc::MXC_VERSION` and `SCHEMA_VERSION`, the version, hash and probe config in `scripts/check-windows.ps1`, and the specs. Validating a generated config against the published schema with Python's `jsonschema` catches shape errors before CI does.
4. Push and read the Windows CI run; it is the only place enforcement runs.
5. In the release notes, tell users to rerun `check-windows.ps1 -Install`, optionally with `-Prune`.

**`available?` and `confirm`.** `available?` requires `wxc-exec.exe` to be found as above and `wxc-exec.exe --probe` reporting tier `base-container`. `confirm` runs the shared probes with Windows commands: `cmd.exe /c type` in place of `cat`, and `curl.exe` (shipped with Windows) writing to `NUL` for the network probe. `scripts/check-windows.ps1` runs a similar set before Cordon is installed.

**`exec` and `relaunch`.** Windows cannot replace a running process image; Crystal's `Process.exec` emulates it by starting the new process and exiting at once, so whoever waits on the original process sees it end early, without the command's output or exit code. `Mxc#exec` instead runs `wxc-exec.exe` with the current process's stdin, stdout and stderr, waits, and exits with its exit code. `Cordon.relaunch` grants the executable itself; a dynamically linked Crystal binary would also need its DLL folder granted, which the static build (see Distributing the CLI) avoids. `relaunch` looks up its default runner only once a relaunch is due: the relaunched copy runs inside the sandbox, where the runner's own tool (`wxc-exec.exe` in `%LOCALAPPDATA%`) is unreadable. Both are validated in CI by `spec/support/exec_helper.cr`, a statically built program the `#exec` specs run, since a spec cannot exec or relaunch its own process: the caller sees the sandboxed command's output and exit code, and the relaunched copy runs at depth 1 and cannot read outside its policy.

**Prerequisites.** Windows 11 (client) with PSEC enabled, and `wxc-exec.exe` locatable as above. PSEC arrives through Windows 11 25H2 cumulative updates: an x64 laptop on build 26200.8893 reported tier `appcontainer-dacl` (no PSEC), and the same laptop reported `base-container` after updating to 26200.9448; the ARM VM has it on 26200.9457. The exact first build is unknown, so `--probe` is the source of truth. Windows Server 2025 (build 26100) lacks PSEC: MXC falls back to tier 3 there, so Cordon does not support it. `wxc-exec.exe` ships in the `@microsoft/mxc-sdk` npm package under `bin/<arch>/`. Node is not needed to use it.

**Validated** (September 2026: Windows 11 Enterprise 25H2 build 26200.9457 in a VM, `@microsoft/mxc-sdk` 0.8.0, schema `0.6.0-alpha`, de-privileged token): stdout capture and exit-code passthrough; read-only, read-write and ungranted paths; network block and allow; host environment not inherited; per-run isolation between concurrent runs; no ACL changes on the host. The statically linked x64 `cordon.exe` built by CI then passed `cordon check`, `confirm`, `run` and `inspect --platform windows` on the same Windows 11 Enterprise ARM VM, running under x64 emulation. CI (`.github/workflows/windows.yml`) runs `scripts/check-windows.ps1 -Install` on the `windows-11-arm` GitHub runner (25H2 build 26200.9457, the same build as the VM), which passes, and on `windows-2025`, where it is expected to fail until Server gains PSEC: that job passes while the check fails, and fails, without failing the workflow, if the check starts passing; the same workflow confirms Cordon builds, and its specs pass, on Windows x64 with Crystal 1.20. Since October 2026 the same CI jobs pass with MXC 1.0.0 (contract `1.0.0`) and Crystal 1.21; the ARM job asks `install-crystal` for `arch: x86_64`, since its auto-detected `aarch64` is offered only from Crystal 1.22. In October 2026 `scripts/check-windows.ps1 -Install` also passed, with MXC 0.8.0 and 1.0.0, on x64 hardware: a managed Windows 11 Enterprise 25H2 laptop, build 26200.9448. The statically linked `cordon.exe` from CI then passed `cordon check`, `confirm`, `run` and `inspect --platform windows` there, running natively. Tier 3 would also need elevated host preparation (`wxc-host-prep` for system-drive metadata and the NUL device), which reinforces the tier-1-only decision.

**`C:\Windows` is always executable; `Preset::System::WINDOWS` covers PowerShell.** Every sandboxed process ran `cmd.exe`, `curl.exe` and `powershell.exe` from `C:\Windows` without a grant: Windows makes that directory readable, and so executable, inside the sandbox, where macOS and Linux need `Preset::System`. Whether MXC's `filesystem.deniedPaths` can narrow this is untested ([#38](https://github.com/ModelArmy/cordon.cr/issues/38)). `C:\Program Files` is not granted, and Windows PowerShell's cmdlet autoloading needs one folder there: without read access to `%ProgramFiles%\WindowsPowerShell\Modules`, no cmdlet autoloads (not even `Write-Output`, which lives under `C:\Windows`), while an explicit `Import-Module` still works. CI showed that folder to be necessary and sufficient; unreadable entries elsewhere in `PSModulePath` do no harm. `Preset::System::WINDOWS` grants exactly that folder, matching the other platforms' presets: a usable baseline shell, no more. Other module folders (Az, SQL Server, per-user modules, PowerShell 7) are left to the user, and may later get a PowerShell preset of their own ([#33](https://github.com/ModelArmy/cordon.cr/issues/33)).

**Enforcement specs.** `spec/cordon/windows_mxc_spec.cr` runs real commands through `Mxc#run` wherever `available?` is true — in CI, the `windows-11-arm` runner after `check-windows.ps1 -Install` — covering output and exit codes (including NTSTATUS crash codes), read-only, read-write and ungranted paths, network block and allow, `policy.env` and the parent environment, PowerShell cmdlets with `Preset::System::WINDOWS`, `confirm`, `exec` and `relaunch`. CI builds `spec-runner.exe` and runs it rather than `crystal spec`, which can fail deleting its own temporary executable ("Access is denied"). The `relaunch` specs need a statically linked helper: CI builds `spec/support/exec_helper.cr` with `--static` and passes its path in `CORDON_EXEC_HELPER`.

**Not yet validated.** Junctions and symlinks inside granted paths ([#35](https://github.com/ModelArmy/cordon.cr/issues/35)); toolchains installed per user (Scoop, user-scope winget), which sit outside the directories readable by default ([#36](https://github.com/ModelArmy/cordon.cr/issues/36)); `pwsh` 7 and Git Bash ([#34](https://github.com/ModelArmy/cordon.cr/issues/34)).

**Distributing the CLI.** The `package` job in `.github/workflows/windows.yml` builds `cordon.exe` twice and uploads each as an artifact: `cordon-windows-x64-static`, built with `--static`, is the release build; `cordon-windows-x64-dynamic` carries Crystal's runtime DLLs and app-local copies of the Visual C++ runtime beside `cordon.exe`, for machines whose security software blocks the static build. Relaunching needs the static build, since `Cordon.relaunch` grants only the executable. A default (dynamic) Windows build of any Crystal program needs `gc.dll`, `pcre2-8.dll` and `iconv-2.dll` beside the executable, plus `VCRUNTIME140.dll` from the Visual C++ Redistributable; the static build needs only DLLs that ship with Windows (`ntdll`, `KERNEL32`, `ADVAPI32`, `dbghelp`), so `cordon.exe` (about 2.9 MB) ships alone. `cordon.pdb` is optional and only improves crash backtraces. These are Crystal's dependencies, not Cordon's: apps using the shard make the same choice in their own builds, and Cordon adds only `wxc-exec.exe`. There is no native ARM64 build ([#39](https://github.com/ModelArmy/cordon.cr/issues/39)): `install-crystal` provides an x86_64 compiler on Windows on ARM too, so ARM machines run the x64 `cordon.exe` under emulation, driving the native arm64 `wxc-exec.exe`. The executable is unsigned: on first run Windows Defender pauses it briefly to scan it, and security software on a managed Mac deleted it on extraction. Signing it is still to do ([#40](https://github.com/ModelArmy/cordon.cr/issues/40)); until then, expect endpoint security to flag the statically linked build (ESET deleted it as `Win64/Spy.Agent_AGen.DX`), most likely because static linking puts the garbage collector's thread suspension and PCRE2's JIT code generation into the one unsigned executable.

**Risks.** Up to 0.8.0, MXC's README called it an early preview whose profiles should not yet be treated as security boundaries; 1.0.0 dropped that warning, but PSEC itself is new. PSEC's behaviour may shift between Windows updates — a clipboard restriction was reported silently unenforced on a prerelease build in September 2026. Pin the schema version and re-run `confirm` after Windows updates.

### GPU access

`allow_gpu` is a capability flag, like `allow_network`, because the two platforms grant it in different ways: Linux by making device nodes visible, macOS by allowing IOKit user clients. A list of paths in `Policy` would fit Linux only. Each runner decides what the flag means; none is verified beyond the rows below, and a platform that is not verified refuses (`PolicyError`) rather than ignoring the flag, since a silent no-op looks exactly like the failure it was set to fix (`no CUDA GPU`, `no Metal device`).

Platform             |`allow_gpu` grants                                                                          |State                                                 
---------------------|--------------------------------------------------------------------------------------------|------------------------------------------------------
Linux, NVIDIA        |`--dev-bind` of `nvidia0…N`, `nvidiactl`, `nvidia-uvm`, found in `/dev` at launch           |verified on aarch64; x86_64 uses the same nodes, unrun
macOS, Apple silicon |`(allow iokit-open (iokit-user-client-class "AGXDeviceUserClient" "IOGPUDeviceUserClient"))`|verified                                              
macOS, Intel         |refused                                                                                     |classes unverified                                    
Windows              |refused                                                                                     |MXC behaviour unverified                              
Linux, AMD and Vulkan|not implemented                                                                             |unverified                                            

**Linux.** `--dev /dev` mounts a minimal devtmpfs holding `null`, `zero`, `urandom` and a few more, so `/dev/nvidia*` does not exist in the sandbox and `cuInit` finds no device (`no CUDA GPU`). A `--bind` cannot fix it: bwrap's manual says only `--dev-bind` allows device access, so `read_write_paths` is no substitute. The runner binds only nodes that exist, and raises `PolicyError` when `nvidiactl`, `nvidia-uvm` or every per-GPU node is missing, which usually means the driver is not loaded. NVIDIA's container documentation says `nvidiactl` and `nvidia-uvm` must be accessible to every container, and gVisor's `nvproxy` exposes the same three kinds of node.

The node set was found by probing a Crystal CUDA training program on an aarch64 host (NVIDIA open kernel module 595.91.07, CUDA 13.1 toolkit, one GPU). All NVIDIA nodes granted, and only `nvidia0`, `nvidiactl` and `nvidia-uvm` granted, both ran at the unsandboxed throughput (about 54k tokens per second against about 53.5k). `nvidia-uvm-tools`, `nvidia-modeset`, `nvidia-caps` and the `nvidia-fs*` nodes (GPUDirect Storage) are not needed for compute and are left out. A caller who needs one has no way to add it yet: `read_write_paths` emits `--bind`, which does not allow device access. Not tested: dropping `nvidia-uvm` alone, more than one GPU, and `/sys` or `ld.so.cache`, which the program did not need. Run through `cordon run --add brew --add system --add cuda --gpu`, with `HOME`, `LIBRARY_PATH` and `LD_LIBRARY_PATH` passed by `--env`, the program trained as in the probes.

Granularity on Linux is the device node. bwrap sees only whether a path exists, so a process holding `nvidiactl` can send the driver any request it accepts; filtering requests would take seccomp (see Known limitations). `CUDA_VISIBLE_DEVICES` hides GPUs from the program's enumeration and is not a control, since a process that can open `/dev/nvidia1` can ignore it.

What `allow_gpu` leaves to the caller on Linux, found in the same probe:
- **Toolkit libraries.** `libnvrtc`, `libcudart` and the like live under `/usr/local/cuda`, outside `SYSTEM_RO_PATHS`; `Preset::Cuda` grants them. `libcuda` is in `/usr/lib/<triplet>`, which is already mounted.
- **Homebrew's libraries.** A program linked against Linuxbrew's `libopenblas` needs `Preset::Brew`, and `LD_LIBRARY_PATH` pointing at it. `/etc/alternatives` was not involved.
- **`HOME`.** It is not in the passthrough set, and with `/etc/passwd` unmounted Crystal's `Path.home` and `Path.cache_dir` raise `getpwuid_r: No such file or directory`. Pass `HOME` with `env`.

**macOS.** Metal reaches the GPU through IOKit, which `(deny default)` blocks, and `BASELINE` grants no `iokit-open`. Denied, the program starts and reports `no Metal device`. The deny log showed no `iokit-open` denial in any run, so the grant was found by bisecting by operation class (see Debugging), not by reading the log. A blanket `(allow iokit-open)` fixed it at full speed (about 37.4k tokens per second, as unsandboxed) but opens every IOKit service, so the profile names user clients instead.

The classes come from Apple's own profiles under `/System/Library/Sandbox/Profiles` (`intelligenceplatformd` and `IntelligencePlatformComputeService` list the compute set; `system.sb` and the paravirtualised GPU profile list the rest). Granting thirteen of them ran at full speed. Granted one at a time, `AGXDeviceUserClient` (37.2k) and `IOGPUDeviceUserClient` (36.9k) each ran at full speed, and none of `AGXCommandQueue`, `AGXDevice`, `AGXSharedUserClient`, `IOAccelContext`, `IOAccelDevice`, `IOAccelSharedUserClient`, `IOAccelSubmitter2`, their `…2` forms, or `IOSurfaceRootUserClient` did; a class that does not exist (the control) failed. So Metal opens whichever of the two answers, and both are granted so that one disappearing leaves the other. This program is compute only: a Metal workload that shares surfaces or textures may need more classes, and `allow_gpu` has no way to add one. To find them, grant one class at a time to the profile from `cordon inspect --platform macos`, with a nonexistent class as the control:

```sh
for c in NoSuchClass IOSurfaceRootUserClient AGXSharedUserClient; do
  { cat /tmp/profile.sb; echo "(allow iokit-open (iokit-user-client-class \"$c\"))"; } > /tmp/try.sb
  env -i PATH="$PATH" perl -e 'alarm shift; exec @ARGV' 15 sandbox-exec -f /tmp/try.sb -- your-command >/dev/null 2>&1
  echo "$c: $?"   # 0 or 142 (SIGALRM, still running) means it got past start-up
done
```

With a device present, Metal prints `sandbox_extension_issue_file failed … Operation not permitted` for the program's own directory and for its cache directories under `/var/folders` (`com.apple.gpuarchiver`, `com.apple.metalfe`). They come from Metal starting up, whether or not a timeout stops the run, and reach stderr, which `cordon run` prints after stdout. Granting `file-write*` changed no throughput. Whether the refused extensions cost start-up time, by keeping Metal from reusing compiled shaders, was not measured. Run through `cordon run --add brew --add system --gpu`, the program trained at about 35k tokens per second (one reading, at step 64).

The macOS probes ran on Apple silicon, macOS 27.2.1 (26B131). `APPLE_SILICON` is a compile-time flag, so an x86_64 build running under Rosetta refuses too; build for arm64.

### Compiling and caches

A command under `allow_gpu` often has to compile: `nvcc` for CUDA, a shader compiler for Metal. Both write caches and temporary files that the sandbox refuses by default. Grants come from the policy file (`read_write_paths`, `tmpfs_paths`); the CLI has no flag for a writable path. Each cache is a place the sandboxed command writes and your unsandboxed programs may later read, so the rule is the one for Crystal's compiler cache: the caller names the directory, and a private one is the default.

**Linux** (aarch64, CUDA 13.1, GCC 15, compute capability 12.1). `nvcc` building a generated program of 60 kernels, through `cordon run --add system --add system-dev --add cuda --gpu`:

Step                                    |Result                                                             
----------------------------------------|-------------------------------------------------------------------
`nvcc --version`                        |runs                                                               
compile, `/tmp` not granted             |fails: `Could not open output file '/tmp/tmpxft_…'`                
compile, `/tmp` as `tmpfs_paths`        |compiles in 1.6 s                                                  
compile, `TMPDIR` in a granted directory|compiles in 1.6 s                                                  
run the compiled binary                 |runs on the GPU                                                    
compile with only `Preset::System`      |fails: `cannot execute 'cc1plus'`, which `Preset::SystemDev` grants

`nvcc` writes its temporary files to `/tmp`, or to `TMPDIR`. A `tmpfs_paths` entry gives a private in-memory `/tmp` that disappears with the sandbox, which is why it is preferred to a directory; it must not hold the project, since it replaces the directory.

The CUDA JIT cache (`~/.nv/ComputeCache` by default, 256 MiB, moved by `CUDA_CACHE_PATH`) holds the machine code the driver builds from PTX. A PTX-only build of the same program, run under the sandbox:

Run                      |Wall time
-------------------------|---------
no cache granted         |1.6 s    
`CUDA_CACHE_DISABLE=1`   |1.6 s    
private cache, first run |1.6 s    
private cache, second run|0.4 s    

The private cache held 2 files, 3.0 MB. For the CUDA training program (a Crystal binary), the steady state was identical in all three runs (305 ms per step, about 53.7k tokens per second); start-up differed, estimated from the steps reached before each timeout at about 1 s with a warm cache, 3.6 s with it disabled and 3.5 s under the sandbox without one. So an unsandboxed warm cache saves a few seconds per start, and a sandbox with no cache pays them every time, without failing. To keep the saving, grant a directory and point `CUDA_CACHE_PATH` at it; it must exist. Pointing it at `~/.nv/ComputeCache` shares the cache with your unsandboxed programs, which is a write channel into them: no integrity check on the cache is documented, so it is the caller's choice to make. Profilers such as Nsight Compute need performance-counter access, a host driver setting that a sandbox cannot grant.

**macOS** (Apple silicon, macOS 27.2.1, Xcode 27, Metal toolchain 27.2).

*Shaders compiled at run time* (`makeLibrary(source:)`, then a compute dispatch) work under `--add system --gpu` with no further grant, whether the program was built outside the sandbox or inside it. Metal's shader cache is `$(getconf DARWIN_USER_CACHE_DIR)com.apple.metal` for a command-line tool, shared with every unsandboxed Metal tool you run. With `com.apple.metal`, `com.apple.metalfe` and `com.apple.gpuarchiver` moved aside, the sandboxed run created none of them and still ran; the existing ones held almost nothing and dated from May. Cordon therefore leaves the cache unwritable. A caller who wants it names the directory in `read_write_paths`, which exists only after Metal has created it once. The `sandbox_extension_issue_file failed` messages in the previous section are the same refusal.

*Compiling with Xcode's tools.* Granting `Preset::SystemDev` and the Metal toolchain root, and calling the tools by full path:

Step                                                     |Result                                                                      
---------------------------------------------------------|----------------------------------------------------------------------------
`swiftc` through the `xcrun` shim, no cache flag         |fails writing `…/C/clang/ModuleCache` in the per-user cache directory       
the same with `-module-cache-path` in a granted directory|builds; `xcrun` warns it cannot write its own cache under `/var/folders/…/T`
`swiftc` by full path, `-sdk` given                      |builds, and the program runs on the GPU                                     
`xcrun metal`                                            |fails: `missing Metal Toolchain`, though it finds it outside the sandbox    
`metal` by full path, `CLANG_MODULE_CACHE_PATH`          |fails writing the module cache: the variable is ignored                     
`metal` by full path, `-fmodules-cache-path`             |compiles `.metal` to `.metallib`                                            

The compilers default to the per-user cache and temp directories, which is the same place as Metal's shader cache, so each needs its cache redirected by a flag. `xcrun` ignores `TMPDIR` and keeps trying `…/T`; its warning is harmless. The Metal toolchain is a downloaded asset, mounted at `/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-<version>.<suffix>/Metal.xctoolchain`, and the path changes with the asset, so no static preset can name it. Find it outside the sandbox with `xcrun -find metal` and grant the `Metal.xctoolchain` directory that holds `usr/bin/metal`, in a policy file generated for the run. The toolchain root was granted throughout and has not been tried without.

In these probes the deny log (`log show` with `eventMessage contains "deny"`) returned nothing, although `dyld` reported `file system sandbox blocked open()`. The tools' own error messages named every path that had to be granted.

Not verified: a Mac with only the Command Line Tools, Intel Macs, offline compiles with other tools (`xcodebuild`, `swift build`), and a Linux GPU other than NVIDIA.

### Platform selection

`Cordon.platform_runners` uses Crystal compile-time flags to return the appropriate runner list:

```crystal
{% if flag?(:linux) %}
  [Bwrap.new] of Runner
{% elsif flag?(:darwin) %}
  [SandboxExec.new] of Runner
{% elsif flag?(:win32) %}
  [Mxc.new] of Runner
{% else %}
  [] of Runner
{% end %}
```

```mermaid
---
displayMode: compact
config:
  layout: elk
  themeVariables:
    fontSize: 12px
---
flowchart TD
    A["Cordon.runner"] --> B{{"**SWITCH** platform_runners\ncompile-time branch"}}
    B -->|"flag :linux"| C["[Bwrap.new]"]
    B -->|"flag :darwin"| D["[SandboxExec.new]"]
    B -->|"flag :win32"| W["[Mxc.new]"]
    B -->|"other"| E["[ ]"]
    C --> F{{"**IF** first.available?"}}
    D --> F
    W --> F
    E --> F
    F -->|"true"| G["Runner instance"]
    F -->|"false"| H["RunnerUnavailableError"]
```

All runners are compiled on all platforms — only the factory list is conditional. This means `Bwrap` and `SandboxExec` are both always available as classes, which is what allows the `inspect` subcommand to generate a Linux bwrap invocation from a macOS machine and vice versa.

`Cordon.runner` calls `available?` on the first runner in the list. If it returns false (e.g. bwrap not installed), it raises `RunnerUnavailableError` with a clear message. The list is ordered by preference; a future multi-runner platform could add fallbacks simply by appending to the list.

### The CLI

The CLI is split across two files: `Cordon::CLI` (the module — routing, argument parsing, exit-code logic) lives in `cordon_cli.cr`, with no top-level side effects, so it's `require`-able from specs and `CLI.run(argv)` is directly testable without spawning a subprocess. The actual executable entrypoint — `exit Cordon::CLI.run(ARGV)` — lives in the separate `cordon_main.cr`, which `shard.yml`'s `main:` target points at.

**Why the split matters, not just style.** `crystal spec` concatenates every file under `./spec` into one compiled program before running it (see "Using the compiler" in the Crystal docs). If the top-level `exit Cordon::CLI.run(ARGV)` line lived in `cordon_cli.cr` itself, then `spec/cordon_cli_spec.cr`'s `require "../src/cordon_cli"` would pull that line into the concatenated spec binary — where it executes for real, with whatever `ARGV` the spec binary was launched with, and `exit`s the process. Depending on where `crystal spec`'s file-concatenation order happens to place `cordon_cli_spec.cr` relative to everything else, this can silently truncate the suite: examples registered before the `exit` line still ran and get reported (as passing, since `crystal spec` passes no CLI arguments through to the concatenated program — `CLI.run([] of String)` with an empty argv routes to `help`, exit code 0), while everything after simply never runs, with no error or warning distinguishing this from a genuinely small, fully-passing suite. This wasn't hypothetical: it silently truncated the suite from 122 examples to 45 on one CI runner, while others happened to concatenate files in an order where it went unnoticed. Keep any top-level `exit`/side-effecting code in a file nothing under `spec/` ever requires.

**Subcommand routing** is a simple `case` on `argv.shift`. Each subcommand is a private class method (`cmd_run`, `cmd_inspect`, `cmd_check`) that parses its own flags with Crystal's `OptionParser`.

**The `--` separator** in `run` is mandatory and parsed before `OptionParser` sees the flags. `argv.index("--")` splits the array into sandbox flags (left) and the command to run (right). This prevents flag collision when the sandboxed command has its own flags (`cordon run --policy p.json -- ls --all`).

**CLI overrides.** `--allow-network` and `--no-network` on `run` override the policy file's `allow_network` field after loading, and `--gpu` and `--no-gpu` do the same for `allow_gpu`. This supports one-off overrides without editing the policy file.

`--env KEY=VALUE` and `--unset-env KEY`, on `run` and `inspect`, do the same for the environment, after presets are merged. Both repeat, and `CLI.apply_env_flags` applies them in command-line order: `--env` sets the name and lifts it from `unset_env`, `--unset-env` removes it from `env` and adds it to `unset_env`, so the last flag for a name wins. They exist because a policy file is data and never expands `$NAME`: a value built from the caller's environment, such as a `PATH` with a directory prepended, is written on the command line, where the shell expands it.

**Presets on the CLI.** `--add PRESET` merges a named static preset (`brew`, `system`, `system-dev` or `cuda`) into the loaded policy. `KNOWN_PRESETS` is the single source of truth for valid names — both the unknown-preset error message and (eventually) any `--help` listing should derive from it rather than hardcoding the list, so it can't drift out of sync as presets are added. `resolve_preset` maps a name to a per-platform `Policy?` via a small private method per preset (e.g. `preset_brew`) rather than a shared macro — different presets support different sets of platforms (Ruby's system layout is Linux-only, for instance), so a one-size-fits-all platform-dispatch macro doesn't generalise. A `nil` result is platform-unsupported, distinct from an unrecognised name, and the CLI reports the two cases differently.

**Builder-style presets on the CLI.** Presets that need a runtime path (see `for_executable` above) get their own flag rather than going through `--add`. `--ruby PATH` on `run` and `inspect` merges `Preset::Ruby.for_executable(path)` into the policy, e.g. `cordon run --ruby $(which ruby) -- ruby script.rb`. `--python PATH` does the same for `Preset::Python.for_executable`. `--ruby-gem-env` goes with `--ruby`: it reads `GEM_HOME` and `GEM_PATH` from the CLI's own environment and passes them to `for_executable`, and is an error without `--ruby`. It is a separate flag because a preset that reads the caller's environment and widens the grant to match is surprising when automatic; a caller who wants it sets the variables in their shell, as chruby does, and names the flag. It warns when neither variable is set, since it would otherwise do nothing silently. `--python-venv PATH` covers Python's second axis of variance — a virtualenv directory rather than an interpreter binary — and merges `Preset::Python.for_venv(path)`, which resolves the venv's base interpreter via its `pyvenv.cfg` and grants access to both. This keeps `--add` reserved for presets with no required argument.

**CLI flag naming for builder-style presets.** As more languages gain more than one builder mechanism, flag names follow `--<language>` for the primary/interpreter builder and `--<language>-<mechanism>` for any additional one — e.g. `--python` (interpreter) and `--python-venv` (environment), not `--venv` (ambiguous once another ecosystem gains an environment concept) or `--py-venv` (inconsistent abbreviation against the unabbreviated `--ruby`/`--python`). Prefer the full language name over an abbreviation even when it's longer to type, since flag names are read far more often than typed, and consistency across flags matters more than terseness on any one of them.

**`inspect` is cross-platform.** Because all runners are always compiled, `--platform linux` works on macOS, `--platform macos` works on Linux, and `--platform windows` works anywhere. On hosts other than Windows, the Windows config shows paths as written: expanding 8.3 short names needs Windows itself. This is useful for reviewing what a policy will produce before deploying to a different OS.

**Exit codes** follow Unix conventions: `0` for success, `1` for any Cordon-level error. The exit code of the sandboxed command is propagated directly when `run` succeeds, except for a command that `run` killed: `124` after `--timeout` and `130` after an interrupt (see [Timeouts and cancellation](#timeouts-and-cancellation-runnerrun)).

### Adding a new platform

To add a runner for a new platform (e.g. FreeBSD via `jail(8)`):

1. Create `src/cordon/freebsd_jail.cr` with a class inheriting `Cordon::Runner`.
2. Implement `available?` (check for the binary), `launch` (translate the policy into a `Launch`), `exec` and `name`. `run` and `spawn` come from the base class. Make sure killing the launcher process ends the sandboxed command, as `spawn`'s cleanup relies on it.
3. Add a public inspection method (`build_argv` or similar) for use by `inspect`.
4. Add `require "./cordon/freebsd_jail"` to `cordon.cr`.
5. Add `FreeBSDJail.new` to the `{% if flag?(:freebsd) %}` branch in `platform_runners`.
6. Add the runner to the `runners` array in `cmd_check` in the CLI.
7. Add a `when "freebsd"` branch in `cmd_inspect`.
8. Add specs covering `build_argv` structure and the `available?` / `run` contract.

No other files need to change. The `Policy` is already complete — the new runner only needs to map existing fields to its native invocation.

### `Preset::Crystal`

A builder rather than constants, because the directories it grants are chosen at runtime. `build(cache_dir:, temp_dir:, shards_cache_dir:, path_env:)` takes them; `with_temp_dir(cache_dir:, shards_cache_dir:, path_env:)` creates the temp directory, yields `build`'s policy and deletes the directory afterwards. `shards_cache_dir` is optional in both and defaults to a `shards` directory inside the temp directory. The CLI exposes the preset as `--crystal-cache DIR|shared`, plus `--shards-cache DIR|shared`, which requires it, and always uses `with_temp_dir`.

**What the compiler needs.** Verified on macOS by running a project's full spec suite (210 examples) under `sandbox-exec`, and on Linux CI by the enforcement spec in `spec/presets/crystal_spec.cr`:

Need                             |Covered by                                               
---------------------------------|---------------------------------------------------------
Compiler, stdlib, LLVM, libraries|The caller: `Preset::Brew`, or the install's own root    
`/bin/sh`, which runs the linker |The caller: `Preset::System`                             
Compiler cache                   |`cache_dir`, via `CRYSTAL_CACHE_DIR`                     
Temp files                       |`temp_dir`, via `TMPDIR`                                 
Shards cache                     |`shards_cache_dir`, via `SHARDS_CACHE_PATH`              
macOS: `cc`, `ld`, the SDK       |Developer directory read-only; `PATH` and `SDKROOT`      
Linux: `cc` and GCC's helpers    |`/etc/alternatives` and `/usr/libexec/gcc`, where present

**The cache directory must always be set.** The compiler takes the first of `CRYSTAL_CACHE_DIR`, `$XDG_CACHE_HOME/crystal`, `~/.cache/crystal`, `~/.crystal` and `./.crystal` that it can create (`compiler/crystal/codegen/cache_dir.cr`). It does not check that it can write there, so on a host with `~/.cache/crystal` an ungranted cache fails rather than falling through. And since `HOME` isn't passed through, inside the sandbox it would otherwise fall through to `./.crystal` in the working directory. `shared_cache_dir` runs the same list, outside the sandbox and from the caller's environment.

**Why the cache is the caller's decision.** The compiler skips code generation for a module whose bitcode matches the cached copy and links the cached object file. A sandboxed command that can write to the cache can therefore plant an object file that the next unsandboxed build links, running code outside the sandbox. A fresh cache per run avoids that, at the price of recompiling everything, the stdlib included, on every run. So `cache_dir` has no default, and the shared cache needs a call whose name says what it is.

**The shards cache.** Shards picks its cache the same way as the compiler, from `SHARDS_CACHE_PATH`, `$XDG_CACHE_HOME/shards`, `~/.cache/shards`, `~/.cache/.shards` and `./.shards` (`Shards.cache_path` in shards' `src/config.cr`); without the variable a sandboxed run lands in the project's `.shards`. The cache holds a bare git mirror per dependency, and shards installs a dependency by running `git --work-tree=<lib/name> checkout <ref> -- .` inside its mirror. Git runs the mirror's hooks, so a sandboxed command that can write to the cache can plant one that runs, unsandboxed, the next time the user installs that dependency in any project, lock file or not. A `post-checkout` hook planted in a mirror ran on the next plain `shards install` (shards 0.20.0, git 2.43). That is worse than the compiler cache, which needs a matching build and a run of the binary. The two caches therefore take separate arguments: an app may share the compiler cache and keep the shards cache isolated. The default, inside the temp directory, is safe and keeps the existing API, at the cost of cloning every dependency on each run; only callers who run shards pay it, and they have already granted network. `shared_shards_cache_dir` runs shards' list outside the sandbox, as `shared_cache_dir` does for the compiler.

**The temp directory.** `with_temp_dir` creates `cordon-crystal-<random>` under `Dir.tempdir` with `Dir.mkdir(path, 0o700)`. `mkdir` fails if the name exists, so no other process can plant a directory or link there first. Only that subdirectory is granted, never the shared temporary folder. The OS removes old temp files eventually — after days on macOS and Linux, and not at all on Windows unless Storage Sense runs — so it is a backstop for a crashed caller, not the cleanup. `Cordon.relaunch` can't use the block, since nothing runs after `exec`.

**macOS: no `xcrun` inside.** `/usr/bin/cc` and `ld` are shims that ask `xcrun` for the active toolchain, and `xcrun` keeps a cache in the shared temporary folder. It ignores `TMPDIR`, and a failure to use the cache is fatal for `cc`; granting the cache would let the sandbox redirect the host's `cc`. Instead, `build` runs `xcode-select -p`, `xcrun --find cc` and `xcrun --show-sdk-path` outside the sandbox on every call, so a toolchain switched with `xcode-select -s` or replaced by an update applies to the next build. The three take 35–60 ms together, against 0.7 s for a warm build of a one-line program (Apple Silicon, Command Line Tools), too little to be worth caching and serving stale paths. It grants the developer directory read-only (plus the toolchain or SDK if either lies outside it), puts the toolchain's `bin` first on `PATH` and sets `SDKROOT`, without which `ld` cannot find `-lz`.

**Linux: the linker's paths.** On Debian and Ubuntu `/usr/bin/cc` is a link through `/etc/alternatives`, which the runner's baseline doesn't bind, so inside the sandbox it dangles and `sh` reports `cc: not found`. GCC then runs `collect2` from `/usr/libexec/gcc`. `LINUX_TOOLCHAIN_PATHS` grants both where they exist, since a policy path compiles to `--ro-bind`, which fails on a missing source. `/etc/alternatives` breaks other tools the same way (`awk`, `editor`), so it may move into `Preset::System::LINUX`.

**Merge order.** `Policy#merge` replaces an `env` key whole and takes the union of path lists. Overriding the preset's `CRYSTAL_CACHE_DIR`, `TMPDIR` or `SHARDS_CACHE_PATH` afterwards therefore moves the variable but keeps the old grant and adds none for the new value — the opposite of what the caller meant. The rule is to merge the preset last and change its directories only through its arguments. `PATH` is the same: the preset prepends to `path_env`, which defaults to the caller's own `PATH`, rather than appending to whatever the merged policy holds. `Preset::Python.for_venv` sets `PATH` the same way, so merging it with the Crystal preset on macOS leaves only the one merged last. The CLI merges presets onto each other first so it knows which variables they set, and `CLI.env_overrides` names the `--env` and `--unset-env` flags that collide:

```mermaid
flowchart LR
  file[Policy file] --> merged[Merged policy]
  named["--add presets"] --> presets[Presets]
  toolchain["--ruby, --python, --python-venv"] --> presets
  crystal["--crystal-cache, --shards-cache"] --> presets
  presets --> merged
  presets -. variables they set .-> check{"--env or --unset-env names one?"}
  check -- yes --> warn[Warn: grant stays, new value has none]
  merged --> overrides["--allow-network, --no-network, --env, --unset-env"]
  overrides --> runner[Runner]
  style warn stroke:#d97706,stroke-width:2px
```

### Adding a new preset

To add a preset for a new toolchain (e.g. `Preset::Python`):

1. Create `src/cordon/presets/python.cr`. If the layout is fixed per platform, define `Policy` constants (`MACOS_ARM_BREW`, `LINUX_SYSTEM`, etc., following `Preset::Brew`'s naming). If the install root varies at runtime (a version manager), add a `for_executable(path)` class method instead, following `Preset::Ruby`'s pattern.
2. No `require` needed — `cordon.cr` already requires `./cordon/presets/*`.
3. Add specs under `spec/presets/python_spec.cr`, covering path contents for each static constant and, if applicable, the symlink-resolution case for `for_executable`.
4. If the preset should be reachable from the CLI: add the name to `KNOWN_PRESETS` and a `when` branch in `resolve_preset` (for static, no-argument presets via `--add`), or a new flag like `--ruby` (for builder-style presets needing a runtime path).
5. Document the preset in the README's Presets section and note any excluded layouts or caveats (e.g. shim-based managers) in DEVELOPMENT.md.

`Preset::System` (see [Exec scoping](#exec-scoping) above) is a complete, minimal example of this pattern end-to-end — static constants, no builder, wired into the CLI's `--add`.

### Known limitations

**macOS BASELINE completeness.** The `BASELINE` in `SandboxExec` covers process lifecycle, Mach IPC, dyld (Intel and Apple Silicon), common device nodes, Darwin/CoreFoundation plumbing, Crystal's per-thread semaphores, syslog, DNS resolver config, and the timezone database — but deliberately not exec access to any binary directory (see [Exec scoping](#exec-scoping) above). Tools that shell out need `Preset::System` merged in explicitly; tools using a language-specific runtime need the matching toolchain preset (`Preset::Ruby`, `Preset::Python`, etc.) or a path added to the caller's own policy. Use the deny log workflow in [Debugging — macOS](#macos-1) to identify what's missing. Toolchain-specific needs belong in a `Preset` rather than the BASELINE; Crystal's semaphores are the one exception, for the reasons in [Crystal's thread semaphores](#macos-the-sandboxexec-runner).

**tmpfs on macOS.** `tmpfs_paths` has different semantics on macOS than on Linux. Documented in-code, but callers should be aware.

**No syscall filtering on Linux.** `bwrap` has no built-in syscall filter. Adding one requires compiling a seccomp-bpf filter and passing it via `--seccomp <fd>`. The `Policy` has no field for this yet — a `denied_syscalls` or `seccomp_profile` field is a natural extension.

**Linux kernel requirements.** bwrap requires unprivileged user namespaces. Two kernel-level settings can block this:
- `kernel.unprivileged_userns_clone=0` — common on older Debian/Ubuntu derivatives; set to `1` to enable.
- `kernel.apparmor_restrict_unprivileged_userns=1` — default on Ubuntu 23.10+; set to `0` to allow bwrap. Alternatively, install an AppArmor profile that grants `userns` to the `bwrap` binary specifically.

Call `available?` before use and surface a clear error if it returns false.

**Windows.** Windows 11 with the process security environment only; Windows Server and older builds are unsupported. See [Windows: the Mxc runner](#windows-the-mxc-runner).

**Descendants on macOS.** A process that called `setsid`, as daemons do, survives the kill of the command that started it. After a plain `spawn`, without `kill_descendants: true`, so does everything else the command started. Survivors stay inside the sandbox, since Seatbelt confinement is inherited, but they can hold the caller's pipes open: reading to end of file then blocks, and if the caller passed an `IO` rather than `:pipe`, Crystal's copying fibers keep `wait` from returning. `run` bounds its wait and sets `descendants_remain?`, which misses a survivor that has closed the output. macOS offers ordinary processes nothing like a PID namespace or job object ([#47](https://github.com/ModelArmy/cordon.cr/issues/47)); see [Process groups on macOS](#process-groups-on-macos).

**Nesting on macOS.** Cordon's own suite cannot run inside Cordon on macOS: its enforcement specs would start `sandbox-exec` inside a sandbox, and an attempt hung. Test sandboxed Crystal work in another project instead.

**Semaphore names on macOS.** The `BASELINE` lets a sandboxed process create named semaphores under `/CRYSTAL/` (see [Crystal's thread semaphores](#macos-the-sandboxexec-runner)). The names are system-wide. A sandboxed process could therefore pre-create the name another Crystal program on the machine will use for its next thread, which then fails to start, or exhaust the system's semaphore limit (`kern.posix.sem.max`). Both are denial of service, not escape, and Cordon sets no resource limits in any case. Opening another program's semaphore stays denied.

**Ruby preset scope.** `Preset::Ruby` intentionally excludes macOS system Ruby (`/usr/bin/ruby`) — its lib paths depend on whichever Xcode/CLT toolchain is active and aren't stable across machines or updates; it's also deprecated for developer use. `Preset::Ruby::LINUX_BREW` only covers `/home/linuxbrew/.linuxbrew`; the per-user `~/.linuxbrew` fallback is a runtime path that can't be known at preset-definition time, same limitation as `Preset::Brew::LINUX`. Both are deliberate scope cuts, not oversights — see the `for_executable` builder for cases a static preset can't cover.

**Python preset on Windows.** `for_executable` takes the folder holding `python.exe` as the install root, since Windows installs keep `Lib` and `DLLs` beside it; walking up two levels, as on macOS and Linux, would grant the install's parent, or the whole drive for `C:\Python312`. There are no static Windows constants yet ([#30](https://github.com/ModelArmy/cordon.cr/issues/30)); the Microsoft Store's `python.exe` is an app alias outside any install root ([#31](https://github.com/ModelArmy/cordon.cr/issues/31)).

**Python preset scope.** `Preset::Python` excludes macOS system Python (`/usr/bin/python3`) and has the same `LINUX_BREW`/`~/.linuxbrew` gap as Ruby, for the same reasons. `for_venv` is read-only by design — it resolves and grants access to an existing environment, but does not cover `pip install` / `uv add`, which need write access to the venv and (for fresh installs) network access; callers needing that should merge in an additional policy rather than expecting the preset to provide it. `for_venv` reads `pyvenv.cfg`'s `executable` key (falling back to `base-executable`, used by virtualenv and some other venv-creating tools) rather than `home` — `home` names a directory, not a binary, so the binary filename would have to be guessed, and `home` is also known to sometimes record an unresolved symlink rather than the real interpreter directory. Both presets assume a single active Python per invocation; `uv`'s own cache and tool-install directories are out of scope, needed by `uv` itself rather than the interpreter at runtime, the same way `gem install` is out of scope for Ruby.

**Crystal preset scope.** `Preset::Crystal` covers the compiler — `crystal build`, `run` and `spec` — and grants no network, which stays the caller's explicit choice. `shards install` and `update` therefore need `allow_network`; without it `git`'s HTTPS helper fails first, on `/etc/ssl/openssl.cnf`, which the macOS runner grants only with network access. With network they work on macOS, keeping their cache in `shards_cache_dir` (see [the shards cache](#presetcrystal)). Windows is unsupported: the compiler there links with MSVC's `link.exe` and the Windows SDK, which nothing has verified under MXC. See [`Preset::Crystal`](#presetcrystal).

**Project-local package managers (Bundler, follow-up).** Python's `uv` defaults to a project-local venv (`.venv` next to `pyproject.toml`), which `for_venv` already covers. Ruby's Bundler has the same capability — `bundle config path` writes a `.bundle/config` pointing at e.g. `vendor/bundle` — but it's an opt-in rather than Bundler's default (which is the shared `$GEM_HOME` that `Preset::Ruby`'s static constants already cover), so `Preset::Ruby` doesn't yet have an equivalent for the vendored case. Worth a `Preset::Ruby.for_bundle(project_root)` later, following the same shape as `for_venv`: read a project-root config file, derive extra paths, merge with the base preset.

## Debugging

Before reaching for the platform violation log, use `cordon inspect` to review the exact profile or flag list that will be used:

```sh
cordon inspect --policy policy.json --platform macos
cordon inspect --policy policy.json --platform linux
cordon inspect --policy policy.json --platform windows
```

This prints the generated SBPL or bwrap argv without executing anything, making it easy to spot missing paths or unexpected allow rules before running the command.

### macOS

On macOS, denied operations are logged by the kernel's Sandbox subsystem. Stream denials in real time by running this in a separate terminal before invoking `cordon run`:

```sh
log stream --predicate 'eventMessage contains "deny"' --level debug
```

Each denial line names the process, the operation, and the path:

```
kernel: (Sandbox) Sandbox: find(83245) deny(1) file-read-data /
```

The operation name maps directly to an SBPL allow rule. For the line above:

```scheme
(allow file-read-data (literal "/"))
```

**Workflow for hardening the BASELINE:**

1. Run the failing command and observe denial lines in the log stream.
2. Add the denied operation to `BASELINE` in `macos_sandbox_exec.cr` if it is required by all processes, or to the policy's path lists if it is path-specific.
3. Rebuild and retest.
4. Repeat until no denials appear and the command exits cleanly.

**An empty deny log is not proof of no denial.** Not every denial is logged: Crystal 1.22's semaphore denial never appeared in `log stream`, though the program hung until it was granted. When a command fails or stalls with nothing logged, bisect by operation class instead. Add one blanket `allow` at a time to the profile from `cordon inspect`, under a time limit, because a missing grant can cause a stall rather than a failure:

```sh
for op in 'file-write*' 'process-info*' 'iokit-open' 'ipc-posix*' 'system*' 'signal' 'user-preference-read' 'mach-priv*' 'default'; do
  { cat /tmp/profile.sb; echo "(allow $op)"; } > /tmp/try.sb
  perl -e 'alarm shift; exec @ARGV' 5 sandbox-exec -f /tmp/try.sb -- your-command >/dev/null 2>&1
  echo "$op: $?"
done
```

Exit code 0 means that class fixed it, 142 (`SIGALRM`) means the command still stalled, and 65 means `sandbox-exec` rejected the rule. The last line, `(allow default)`, is the control: if even that doesn't help, the sandbox is not the cause. Once a class fixes it, narrow it to the specific operations and the name or path, as `BASELINE`'s semaphore rule does. For a stall, `sample <pid>` shows where the command is stuck. `sandbox-exec` replaces itself with the command, so the PID is the command's own.

**Symlinked paths require two entries.** SBPL matches rules against the path the kernel resolves to after following symlinks — but a deny fires at the symlink node itself before the kernel ever follows it. If a path in a denial log is a symlink, both the symlink path and its real target need a rule. For example, `/etc/resolv.conf` symlinks to `/private/var/run/resolv.conf` on macOS; only allowing the resolved target leaves the symlink traversal denied. Use `realpath <path>` to find the target and add both literals.

**Reading the exit code.** Signal exits typically mean a critical operation was denied during process startup before any output was produced. The mapping is `exit_code = 128 + signal_number`, so exit code 134 = SIGABRT (signal 6). This almost always points to a missing dyld or Mach IPC permission in the BASELINE rather than a policy path issue.

**Architecture-specific BASELINE entries.** The dyld shared cache lives at different paths on Intel and Apple Silicon:

Architecture  |dyld shared cache path             
--------------|-----------------------------------
Intel (x86_64)|`/private/var/db/dyld`             
Apple Silicon |`/System/Volumes/Preboot/Cryptexes`

Both are in the BASELINE. SIGABRT with no denial lines is the symptom when the wrong one is missing.

**Benign log noise.** The following kernel message is harmless and can be ignored — it is not a sandbox denial:

```
cordon[PID] triggered unnest of range ... of DYLD shared region
```

This appears when `sandbox-exec` intercepts process startup and causes the kernel to create a private copy of a dyld shared region. It is a normal side effect of the sandbox mechanism.

**Iterating without rebuilding.** Use `cordon inspect` to write the SBPL to a file and test it directly with `sandbox-exec`, avoiding a full rebuild cycle:

```sh
cordon inspect --policy policy.json --platform macos > /tmp/profile.sb
sandbox-exec -f /tmp/profile.sb -- your-command
```

Once the profile works, bring the additions back into the BASELINE or policy and rebuild.

Run directly, `sandbox-exec` passes the command your whole environment, where Cordon passes only `DEFAULT_ENV_PASSTHROUGH` and the policy's `env`. To reproduce what the command sees under Cordon, start it with `env -i`, e.g. `env -i PATH="$PATH" TERM="$TERM" LANG="$LANG" sandbox-exec -f /tmp/profile.sb -- your-command`, adding the policy's variables.

### Linux

**Local testing via container.** Bubblewrap needs unprivileged user namespaces, which a plain container usually can't provide — but `compose.yml` at the repo root runs a privileged `crystallang/crystal` container specifically so `bwrap` works inside it. This has been confirmed to work with `podman compose` on macOS (via `podman machine`), and should work equally with `docker compose`.

```sh
podman compose up -d
podman compose exec dev /bin/bash
```

The container mounts `./tmp` (repo root) to `/data`, not the repo itself — so get the source in before running specs. From the host:

```sh
git clone https://github.com/ModelArmy/cordon.cr.git tmp/cordon.cr
# after editing, resync just the source and specs:
cp -R ./src ./spec tmp/cordon.cr/
```

Then, inside the container:

```sh
cd /data/cordon.cr
crystal spec
```

The `#run` specs in `linux_bwrap_spec.cr` also need `netcat-openbsd` for the network-denial checks (`apt-get install -y netcat-openbsd` inside the container) — `crystallang/crystal` doesn't ship it, and CI's `ubuntu-latest` runner installs it via the same step. These specs skip themselves with a `pending` rather than fail if `nc` isn't found, so a missing package shows up as skipped, not red.

**Denials are reported as a missing file, not a permission error.** Unlike macOS's `EPERM`, a path bwrap won't mount inside the sandbox genuinely doesn't exist from the sandboxed process's point of view — so failures surface as `ENOENT` ("no such file or directory") whether the real problem is "outside the policy" or "you mistyped the path." There is no separate log stream to check, and no exit-code convention distinguishing the two the way `128 + signal` does on macOS; treat any unexpected `ENOENT` for a path you expected to be reachable as "check the policy first."

### Crystal programs that die at start-up

`Crystal.main` cannot print an exception raised before the default execution context exists; the program reports `Thread#execution_context cannot be nil` from its exit path instead, which hides the real error (the `PWD` case above did this). A test program that defines its own entry point prints it:

```crystal
fun main(argc : Int32, argv : UInt8**) : Int32
  GC.init
  Crystal.init_runtime
  begin
    Crystal.main_user_code(argc, argv)
    STDOUT.flush
    0
  rescue ex
    message = "#{ex.class}: #{ex.message}\n"
    LibC.write(2, message, message.bytesize)
    1
  end
end
```

`LibC.write` avoids Crystal's IO, which may not be initialised yet.

## Contributions

See [README](./README.md)
