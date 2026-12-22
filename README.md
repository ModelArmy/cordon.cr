# Cordon

> **Usable on macOS and Linux. Windows 11 support is in preview.**

A Crystal shard for running shell commands inside a platform-native "cordon" or sandbox, with a configurable access policy.

Platform  |Mechanism                                                  |Status    
----------|-----------------------------------------------------------|----------
macOS     |`sandbox-exec` + SBPL profiles (Seatbelt)                  |✔️ Tested  
Linux     |`bwrap` (Bubblewrap) user namespaces                       |✔️ Tested  
Windows 11|`wxc-exec.exe` (Microsoft MXC) process security environment|🧪 Preview

On Windows, install MXC and check support with `scripts/check-windows.ps1 -Install` (Windows 11 only; Windows Server is not supported). Microsoft describes MXC as an early preview.

## Usage as a shard

Add to your `shard.yml`:

```yaml
dependencies:
  cordon:
    github: modelarmy/cordon.cr
```

Then `shards install`.

### Confirm it actually works on this host

Install a sandbox tool and it *looks* ready — but presence isn't the same as enforcement. `bwrap` can be on `PATH` and still fail at runtime for reasons that have nothing to do with whether it's installed: unprivileged user namespaces disabled by the kernel, an AppArmor profile restricting them (the default on Ubuntu 23.10+/24.04+), a container missing the right capabilities. Some of these fail *silently* — the tool exits `0` without confining anything at all.

Run this once per host before trusting it:

```sh
cordon confirm
```

or from Crystal:

```crystal
report = Cordon.confirm
puts report
exit 1 unless report.ok?
```

This spawns a few real probe commands — attempting a read that should be denied, one that should be allowed, and an outbound connection that should be blocked — and reports pass/fail for each, with captured output and a troubleshooting hint on failure. It's slower than a presence check (see [Checking runner availability](#checking-runner-availability) below) because it actually exercises the sandbox, so run it explicitly rather than on every startup — once when setting up a new host, or when a user reports that sandboxing "doesn't seem to be working."

### Quick start

A few common cases, using each preset's `for_current_platform` convenience method — no need to pick the right platform-specific constant by hand:

**Run a command with no access beyond its own location and a workspace directory:**

```crystal
require "cordon"

policy = Cordon::Policy.build do |policy|
  policy.read_only "/opt/mytools"      # where some-tool lives
  policy.read_write "/tmp/workspace"
end
result = Cordon.run(["/opt/mytools/some-tool", "--flag"], policy)
```

The command's own location must be granted like anything else — see the model paragraph below.

**Run a Homebrew-installed tool:**

```crystal
policy = Cordon::Policy.build(&.read_write("/tmp/workspace"))
  .merge(Cordon::Preset::Brew.for_current_platform)
result = Cordon.run(["jq", ".", "data.json"], policy)
```

**Run a Ruby or Python script:**

```crystal
policy = Cordon::Policy.build(&.read_write("/tmp/workspace"))
  .merge(Cordon::Preset::Ruby.for_current_platform(with_brew: true))
result = Cordon.run(["ruby", "script.rb"], policy)
```

**Let the command shell out** (`system()`/`popen()`, a `#!/bin/sh` line):

```crystal
policy = Cordon::Policy.build(&.read_write("/tmp/workspace"))
  .merge(Cordon::Preset::System.for_current_platform)
```

**The model in one paragraph:** a sandboxed process can only read, write, and exec what its `Policy` explicitly grants. An empty policy denies network and denies every path — including the location of the command you asked Cordon to run. Naming a binary is not authority to run it: the policy defines the perimeter, and a command outside that perimeter is refused rather than admitted. So an empty policy will not let you launch the system's own `ruby`, `sh`, or `python3`, and will not let a command you *did* grant shell out to them either. Presets (`Brew`, `System`, `Ruby`, `Python`, `Crystal`) are pre-built `Policy` objects for common cases; merge them in rather than listing paths by hand. `for_current_platform` is a convenience over picking the right platform-specific constant yourself — it raises `UnsupportedPlatformError` rather than silently guessing.

That covers most use cases. The rest of this section goes deeper: building a policy from scratch, exactly what each field grants, and why exec access works the way it does — worth reading before running anything sensitive through Cordon.

### Defining a policy

```crystal
require "cordon"

policy = Cordon::Policy.build do |p|
  p.read_only "/usr/share/myapp"   # paths the process may read
  p.read_write "/tmp/workspace"    # paths the process may read and write
  p.tmpfs "/tmp"                   # in-memory scratch space (Linux); RW grant (macOS)
  p.allow_network = false          # deny all network access
  p.allow_gpu = false              # deny GPU access (see GPU access below)
  p.working_dir = "/tmp/workspace"
  p.env["APP_ENV"] = "sandbox"     # explicit env vars inside the sandbox
end
```

All fields are optional. Omitted fields default to the safest option: no network, no paths, no extra env vars.

**The environment is not inherited.** The sandboxed command sees only a small passthrough set from your environment (`PATH`, `TERM`, `LANG`, `LC_ALL`, `LANGUAGE`, `TZ` on Linux, plus `PWD` on macOS), plus whatever `env` sets. `unset_env` removes names from the result, passthrough ones included. See [DEVELOPMENT.md](./DEVELOPMENT.md#the-environment) for each platform's set.

**Exec follows read access, and nothing is exec-able by default.** A process can exec a binary if it can read it — `read_only_paths`, `read_write_paths`, and `tmpfs_paths` double as the set of paths a sandboxed process may launch programs from. There is no exception for the command Cordon was asked to run: it must be covered by the policy like anything else, or it will not launch. Cordon does **not** grant exec access to standard system directories (`/bin`, `/usr/bin`, etc.) automatically — an empty policy will not let your command shell out to the system's own `ruby`, `python3`, or `sh`, even if it can read the filesystem elsewhere. If your command needs to shell out (`system()`/`popen()`, a `#!/bin/sh` script, spawning another interpreter), merge in `Preset::System` — see [Presets](#presets) below.

Policies can also be loaded from a JSON file:

```crystal
policy = Cordon::Policy.from_json(File.read("policy.json"))
```

```json
{
  "read_only_paths":  ["/usr/share/myapp"],
  "read_write_paths": ["/tmp/workspace"],
  "tmpfs_paths":      ["/tmp"],
  "allow_network":    false,
  "working_dir":      "/tmp/workspace",
  "env":              { "APP_ENV": "sandbox" }
}
```

### GPU access

`allow_gpu` lets the sandboxed command use the GPU: CUDA on Linux (NVIDIA), Metal on macOS (Apple silicon). It is off by default and never part of a preset, because it exposes the GPU driver's kernel interface to the command.

```crystal
policy = my_policy.merge(Cordon::Preset::Cuda.for_root) # Linux: the CUDA toolkit's libraries, read-only
policy.allow_gpu = true
```

Platform            |What `allow_gpu` grants                                                              |Status                                                          
--------------------|-------------------------------------------------------------------------------------|----------------------------------------------------------------
Linux               |`/dev/nvidia0…N`, `/dev/nvidiactl` and `/dev/nvidia-uvm`, whichever GPUs the host has|verified on aarch64; raises `PolicyError` when a node is missing
macOS, Apple silicon|the `AGXDeviceUserClient` and `IOGPUDeviceUserClient` IOKit user clients             |verified                                                        
macOS, Intel        |                                                                                     |raises `PolicyError`                                            
Windows             |                                                                                     |raises `PolicyError`                                            

It grants the device interface and nothing else. The libraries a CUDA program loads are yours to grant (`Preset::Cuda` covers the toolkit; `Preset::Brew` covers Homebrew's), and so are the environment variables that point to them. See [DEVELOPMENT.md](./DEVELOPMENT.md#gpu-access) for what was measured and what is not yet verified.

Compiling GPU code works too. On Linux, `nvcc` needs the host compiler's helpers and headers (`--add system-dev`) and somewhere to write temporary files, which a `tmpfs_paths` entry for `/tmp` provides, and a private directory for the JIT cache saves recompiling PTX on every start:

```json
{
  "read_write_paths": ["/home/me/project"],
  "tmpfs_paths": ["/tmp"],
  "working_dir": "/home/me/project"
}
```

```sh
mkdir -p /home/me/project/.cuda-cache
cordon run --policy policy.json --add system --add system-dev --add cuda --gpu \
  --env PATH=/usr/local/cuda/bin:/usr/bin:/bin --env CUDA_CACHE_PATH=/home/me/project/.cuda-cache \
  -- nvcc -o k k.cu
```

The project directory must not itself be under `/tmp`, which this policy replaces with an empty tmpfs. Grants come from the policy file only; the CLI has no flag for a writable path. On macOS, shaders compiled at run time work with `--gpu` alone; DEVELOPMENT.md has the recipe for compiling with Xcode's tools. The caches are covered in [DEVELOPMENT.md](./DEVELOPMENT.md#compiling-and-caches).

### Running a command

```crystal
result = Cordon.run(["python3", "script.py"], policy)

if result.success?
  puts result.stdout
else
  STDERR.puts result.stderr
  exit result.exit_code
end
```

`Cordon.run` selects the appropriate runner for the current platform automatically. Exit codes follow Unix conventions; signal exits are mapped to `128 + signal_number`.

### Stopping a command that doesn't finish

`Cordon.run` waits for the command to exit, however long that takes. Give it a *timeout*, a `Cordon::Cancellation` token to cancel from elsewhere, or both, and it kills the command and returns what the command had written so far:

```crystal
token = Cordon::Cancellation.new
Process.on_terminate { token.cancel } # your application's own interrupt

result = Cordon.run(["make", "test"], policy, timeout: 10.minutes, cancel: token)

if result.timed_out? || result.cancelled?
  puts result.stdout # whatever the command wrote before it was killed
end
```

A killed command has no grace period, and its `exit_code` is the signal's (137 on Unix). A token stays cancelled for good, may be shared by several runs, and is safe to cancel from any fiber; a run given a cancelled token starts nothing, and returns exit code 130. Processes the command started are killed with it.

Two things differ on macOS:

- A process that detached itself with `setsid`, as daemons do, survives. If it keeps the command's output open, `run` stops waiting for the output 2 seconds after the kill and `result.descendants_remain?` is true.
- A command given a *timeout* or a token no longer receives the terminal's Ctrl-C. If Ctrl-C ends your program, the command keeps running, so pass a token and cancel it from `Process.on_terminate`, as above.

### Talking to a running command

`Cordon.run` waits for the command to exit. For a command that talks to its caller while it runs, such as a language server or a worker driven over stdin and stdout, `Cordon.spawn` yields the running process instead:

```crystal
reply = Cordon.spawn(["cat"], policy, input: :pipe, output: :pipe) do |process|
  process.input.puts "hello"
  process.output.gets # => "hello"
end
```

The redirects go to `Process.new` unchanged. When the block ends, by returning, raising or `break`, the process is killed if it is still running and waited for, and any exception from the block is re-raised; the block's value is returned. Calling `process.wait` inside the block is safe. Killing the yielded process ends the sandboxed command on every platform.

On Linux and Windows, processes the command started end with it. On macOS they keep running unless you pass `kill_descendants: true`. The command then no longer receives the terminal's Ctrl-C and can't read from the terminal, so give it a piped or closed stdin and handle interrupts in your program.

### Inspecting the generated invocation

Both runners expose their native policy representation without executing, which is useful for logging, auditing, or iterating on a policy:

```crystal
# Linux: print the bwrap flag list
runner = Cordon::Bwrap.new
puts runner.build_argv(["python3", "script.py"], policy).join(" ")

# macOS: print the SBPL profile
runner = Cordon::SandboxExec.new
puts runner.generate_profile(policy)

# Windows: print the MXC config
runner = Cordon::Mxc.new
puts runner.build_config(["python.exe", "script.py"], policy)
```

### Checking runner availability

```crystal
Cordon.platform_runners.each do |runner|
  puts "#{runner.class}: #{runner.available? ? "available" : "not found"}"
end
```

`available?` only checks that the sandbox binary is present on `PATH` — it's a fast, cheap presence check, not a guarantee that sandboxing actually works. For that, use `Cordon.confirm` (or `cordon confirm` from the CLI) — see [Confirm it actually works on this host](#confirm-it-actually-works-on-this-host) above.

### Merging policies

Policies can be merged to layer reusable building blocks on top of a base policy:

```crystal
merged = my_policy.merge(other_policy)
```

Merge rules:
- **Path arrays** (`read_only_paths`, `read_write_paths`, `tmpfs_paths`, `unset_env`): union, duplicates removed.
- **`allow_network`**, **`allow_gpu`**: `true` if either policy allows it.
- **`new_session`**: `true` if either policy requires it.
- **`working_dir`**: `other` wins if set, otherwise `self` is kept.
- **`env`**: merged; `other` wins on key collision.

`merge` returns a new `Policy`; neither original is modified.

### Relaunching the current process inside a sandbox

An app can sandbox itself, rather than shelling out to a separate command, by relaunching its own binary inside Cordon:

```crystal
Cordon.relaunch(my_policy)
# only reached once already running inside the sandbox
run_untrusted_code
```

`relaunch` re-executes the current process (via `Process.executable_path` and `ARGV`) inside a sandbox governed by `my_policy`, and does not return on success — the calling process image is replaced, same as `exec(1)`. Call it once, early, before any untrusted code runs.

**Your policy must account for the binary's dependencies, or the relaunched process will fail to start.** `relaunch` merges in a read-only grant for the executable itself, so the binary is always readable and exec-able. It grants nothing else — deliberately, since granting the containing directory would make every sibling binary exec-able inside the cordon. Everything the binary needs at load time is your policy's responsibility:

- **Shared libraries.** System libraries (`/usr/lib`, `/lib`, and on macOS the dyld shared cache) are covered by each runner's baseline. Anything outside that is not. A Crystal binary built on macOS links against Homebrew-supplied libraries such as `pcre2`, `libgc`, and `libevent` under `/opt/homebrew/lib`, so it needs `Preset::Brew` merged in — without it, the relaunched process dies in dyld before `main`.
- **Data files, config, and anything read at startup** — same rule, no special treatment.

Because the failure happens after the process image has been replaced, it surfaces as a loader error or a signal-kill rather than a Cordon exception. Check the policy with `cordon inspect` first, and test relaunch on each platform you ship to:

```crystal
# A self-sandboxing binary that links against Homebrew libraries.
policy = Cordon::Policy.build(&.read_write("/tmp/workspace"))
  .merge(Cordon::Preset::Brew.for_current_platform)

Cordon.relaunch(policy)
```

`relaunch` tracks how many times the process has relaunched itself via an env var (`CORDON_RELAUNCH_DEPTH` by default), so the sandboxed copy doesn't try to relaunch itself again. **This is a re-entrancy guard, not a security boundary** — anything already able to set env vars for the process before Cordon runs could set this var to skip relaunch entirely, but that's equivalent to just invoking the unsandboxed binary directly. All real protection comes from the sandbox applied on the first hop, before any untrusted code has run.

### Presets

Cordon ships pre-defined policies for common toolchains under `Cordon::Preset`. Merge one into your policy rather than enumerating paths manually:

```crystal
# Homebrew on Apple Silicon
policy = my_policy.merge(Cordon::Preset::Brew::MACOS_ARM)

# Homebrew on Intel macOS
policy = my_policy.merge(Cordon::Preset::Brew::MACOS_INTEL)

# Homebrew on Linux
policy = my_policy.merge(Cordon::Preset::Brew::LINUX)
```

Presets only add permissions — they never enable network access or override your `working_dir` unless you merge them in that order intentionally.

#### System

Grants read (and therefore exec) access to `/bin` and `/usr/bin` — the standard system binary directories, deliberately excluded from Cordon's default policy (see the exec note above). Merge this in when your command needs to shell out:

```crystal
policy = my_policy.merge(Cordon::Preset::System::MACOS)   # or ::LINUX, ::WINDOWS
```

On Windows, `C:\Windows` (with `cmd.exe` and `powershell.exe`) is usable without a grant; `Preset::System::WINDOWS` instead grants `%ProgramFiles%\WindowsPowerShell\Modules`, without which no PowerShell cmdlet autoloads.

Scoped to `/bin` and `/usr/bin` only — `/usr/sbin` and `/sbin` (system administration tools) are excluded, since a sandboxed process has no ordinary reason to reach them. Add them to your own policy with `read_only` if you specifically need something there. Also available via the CLI as `--add system`.

#### System dev

Grants read-only access to the operating system's own C and C++ build tools, so a compiler run inside the sandbox finds its helper programs, headers and SDK. It is the development counterpart of `System`, which grants the compilers' binaries themselves: merge both to compile.

Platform|What it grants, read-only
--------|--------------------------
Linux   |`/etc/alternatives`, `/usr/libexec/gcc` and `/usr/include`, those that exist on this distribution
macOS   |the active developer directory's bundle (`Xcode.app`, or the Command Line Tools directory), the SDK when it lies outside it, and Xcode's licence record
Windows |not supported

```crystal
policy = my_policy
  .merge(Cordon::Preset::System.for_current_platform)
  .merge(Cordon::Preset::SystemDev.for_current_platform)
```

It grants no write access and sets no environment variables. A compiler whose cache defaults to your per-user cache directory needs it pointed at a directory your policy makes writable, on its command line: `swiftc -module-cache-path DIR`, `metal -fmodules-cache-path DIR`. On macOS, call the compilers by full path (`xcrun -find swiftc`): the `xcrun` shims do not find the Metal toolchain from inside the sandbox. The Metal toolchain, a separate download, is not part of this preset. Also available via the CLI as `--add system-dev`; see [DEVELOPMENT.md](./DEVELOPMENT.md#compiling-and-caches) for what was verified.

#### Ruby

Static presets cover known fixed layouts (Homebrew, system packages):

```crystal
policy = my_policy.merge(Cordon::Preset::Ruby::MACOS_ARM_BREW)
policy = my_policy.merge(Cordon::Preset::Ruby::MACOS_INTEL_BREW)
policy = my_policy.merge(Cordon::Preset::Ruby::LINUX_SYSTEM)
policy = my_policy.merge(Cordon::Preset::Ruby::LINUX_BREW)
```

For version-managed rubies (`ruby-install`, `rbenv`, `chruby`, `asdf`), where the install root varies at runtime, derive a policy from the actual binary instead:

```crystal
policy = my_policy.merge(Cordon::Preset::Ruby.for_executable("/path/to/ruby"))
```

`for_executable` resolves symlinks and works for any self-contained Ruby install tree. For shim-based managers, resolve the real binary first — `rbenv which ruby` or `asdf which ruby` — since the shim itself isn't the binary to point at.

All Ruby presets include the per-user gem directory RubyGems uses (`~/.gem`, or `~/.local/share/gem` when `~/.gem` doesn't exist), each only if it exists. macOS system Ruby is intentionally not covered — its lib paths depend on the active Xcode/CLT toolchain and aren't stable. See [DEVELOPMENT.md](./DEVELOPMENT.md) for the full rationale.

The sandbox doesn't inherit `GEM_HOME` or `GEM_PATH`, so gems a version manager keeps elsewhere aren't found. chruby, for instance, puts them in `~/.gem/ruby/<full version>`. Pass the caller's values to `for_executable`, which grants each directory that exists, read-only, and sets the variables:

```crystal
policy = my_policy.merge(Cordon::Preset::Ruby.for_executable(
  ruby_path, gem_home: ENV["GEM_HOME"]?, gem_path: ENV["GEM_PATH"]?))
```

Nothing is read from the environment unless you pass it. Merge the preset last: another policy's `env` that sets `GEM_HOME` or `GEM_PATH` moves the variable but not the grant.

#### Python

Static presets cover known fixed layouts the same way Ruby's do:

```crystal
policy = my_policy.merge(Cordon::Preset::Python::MACOS_ARM_BREW)
policy = my_policy.merge(Cordon::Preset::Python::MACOS_INTEL_BREW)
policy = my_policy.merge(Cordon::Preset::Python::LINUX_SYSTEM)
policy = my_policy.merge(Cordon::Preset::Python::LINUX_BREW)
```

For version-managed interpreters (`pyenv`, `uv python install`), use `for_executable`, same as Ruby:

```crystal
policy = my_policy.merge(Cordon::Preset::Python.for_executable("/path/to/python3"))
```

Python also has virtual environments, which `uv` and `python -m venv` both create — typically at `.venv` next to a project's `pyproject.toml`. A venv is a thin directory pointing back at a base interpreter rather than containing a full one, so `for_venv` reads its `pyvenv.cfg`, resolves the base interpreter, and grants access to both:

```crystal
policy = my_policy.merge(Cordon::Preset::Python.for_venv("/path/to/project/.venv"))
```

`for_venv` also activates the venv, as its `activate` script does: it sets `VIRTUAL_ENV` and puts the venv's `bin` directory (`Scripts` on Windows) first on `PATH`, so `python3` and the venv's console scripts resolve to the venv. Its `PATH` replaces yours on merge, so pass yours as `path_env:` if your policy sets one.

`for_venv` is read-only — it covers running a script against an already-resolved environment, not `pip install` / `uv add`. macOS system Python is excluded for the same reason as Ruby's.

#### CUDA

`Preset::Cuda` grants the CUDA toolkit read-only: the runtime, compiler and math libraries (`libcudart`, `libnvrtc`, cuBLAS) that a CUDA program loads from `/usr/local/cuda`. It grants the directory a symlinked root resolves to as well, and raises `PolicyError` when the toolkit is not installed. It grants no GPU access, so pair it with `allow_gpu`, and it sets no environment variables: a program that finds its libraries through `LD_LIBRARY_PATH` gets them from your `env`. Linux only; also available via the CLI as `--add cuda`.

```crystal
policy = my_policy.merge(Cordon::Preset::Cuda.for_root)             # /usr/local/cuda
policy = my_policy.merge(Cordon::Preset::Cuda.for_root("/opt/cuda"))
```

#### Crystal

`Preset::Crystal` lets the `crystal` compiler build, run and spec programs inside the sandbox. It grants the compiler a cache directory and a temp directory, and `shards` a cache directory, read-write, and points `CRYSTAL_CACHE_DIR`, `TMPDIR` and `SHARDS_CACHE_PATH` at them. On macOS it also grants the developer tools and sets `PATH` and `SDKROOT`, so the compiler reaches `cc`, `ld` and the SDK without `xcrun`; on Linux it grants the linker's paths outside the runner's baseline. It does not grant the compiler itself, `/bin/sh` (which runs the linker) or the network — merge `Preset::Brew`, `Preset::System` and anything `shards` needs yourself:

```crystal
policy = my_policy
  .merge(Cordon::Preset::Brew.for_current_platform)
  .merge(Cordon::Preset::System.for_current_platform)

# A fresh temp directory, deleted when the block returns
Cordon::Preset::Crystal.with_temp_dir(cache_dir: "/path/to/cache") do |crystal|
  Cordon.run(["crystal", "spec"], policy.merge(crystal))
end

# A temp directory you create and delete yourself
crystal = Cordon::Preset::Crystal.build(cache_dir: "/path/to/cache", temp_dir: my_temp_dir)
```

**Choose the cache deliberately.** The compiler reuses a cached object file when the new code compiles to identical bitcode, so a command that can write to a cache can plant code that a later build links. `cache_dir` has no default: give each sandboxed use its own directory, or pass `Cordon::Preset::Crystal.shared_cache_dir` — the directory your own builds use, found the way the compiler finds it — and accept that the sandbox can then write code your next unsandboxed build may link. A fresh cache is safe but slow; a persistent one of your own is the usual middle.

The shards cache defaults to a directory inside the temp directory, so `shards install` clones every dependency again on each run. Pass `shards_cache_dir:` to keep one of your own. `Cordon::Preset::Crystal.shared_shards_cache_dir` is the one your own `shards` uses; sharing it is riskier than sharing the compiler's, because the cache holds git mirrors in which `shards` runs `git`, so the sandbox could plant a git hook that runs outside it the next time you install a dependency.

**Merge the preset last, and change its directories only through its arguments.** Setting `CRYSTAL_CACHE_DIR`, `TMPDIR` or `SHARDS_CACHE_PATH` in another policy's `env` moves the variable but not the grant: the preset's directory stays writable and the new one is not granted. On macOS the preset's `PATH` replaces yours on merge, so pass yours as `path_env:` if your policy sets one.

**Linuxbrew.** A program built by Linuxbrew's `crystal` finds `libgc` only through `LD_LIBRARY_PATH`, which Cordon does not pass. Add `--add brew` and `--env LD_LIBRARY_PATH=/home/linuxbrew/.linuxbrew/lib` to run what the compiler built; the compiler itself needs neither. Crystal from the official tarball or package links `libgc` statically and needs nothing.

Windows is not supported yet; `build` raises `UnsupportedPlatformError`.

## CLI

> **Note:** The CLI is not yet distributed as a release binary. If you need it today, build from source — see [DEVELOPMENT.md](./DEVELOPMENT.md). A release workflow is planned.

The CLI supports the following subcommands:

```sh
# Run a command inside a sandbox
cordon run --policy policy.json -- command [args...]

# Kill the command after 30 seconds (exit code 124); an interrupt (Ctrl-C)
# kills it too (exit code 130). Either way its output so far is printed
cordon run --policy policy.json --timeout 30 -- ./flaky-test

# Run a brew-installed command
cordon run --policy policy.json --add brew -- brew list

# Set or remove variables inside the sandbox; your shell expands $PATH here,
# which a policy file never does
cordon run --policy policy.json --env PATH="/opt/tools/bin:$PATH" -- make
cordon run --policy policy.json --unset-env TZ -- date

# Run a Ruby script, deriving the policy from the active ruby binary
cordon run --ruby $(which ruby) -- ruby script.rb
cordon run --ruby $(rbenv which ruby) -- ruby script.rb

# Carry GEM_HOME and GEM_PATH from your shell (chruby sets both) into the sandbox
cordon run --ruby $(which ruby) --ruby-gem-env -- ruby script.rb

# Run a Python script, deriving the policy from the active python3 binary
cordon run --python $(which python3) -- python3 script.py

# Run a Python script inside a project's virtualenv
cordon run --python-venv .venv -- python3 script.py

# Run a project's specs with the Crystal compiler, using a cache of your own,
# or the cache your unsandboxed builds use (see Presets: Crystal)
cordon run --add brew --add system --crystal-cache ~/.cache/cordon/crystal -- crystal spec
cordon run --add brew --add system --crystal-cache shared -- crystal spec

# Install dependencies with shards, keeping its cache between runs
cordon run --add brew --add system --crystal-cache ~/.cache/cordon/crystal \
  --shards-cache ~/.cache/cordon/shards --allow-network -- shards install

# Use the GPU: CUDA on Linux (with the toolkit preset), Metal on macOS
cordon run --add brew --add system --add cuda --gpu -- bin/train --device cuda
cordon run --add brew --add system --gpu -- bin/train --device metal
cordon run --policy policy.json --add system --add system-dev -- cc -o hello hello.c

# Print the native invocation without executing
cordon inspect --policy policy.json [--platform linux|macos]

# Preview the effect of a preset without executing
cordon inspect --policy policy.json --add brew [--platform linux|macos]
cordon inspect --ruby $(which ruby) [--platform linux|macos]
cordon inspect --python-venv .venv [--platform linux|macos]

# Check which sandbox runners are available on this host (presence only)
cordon check

# Confirm the sandbox actually enforces isolation on this host
cordon confirm
cordon confirm --json
```

Options apply in a fixed order: the policy file, then presets, then `--allow-network`/`--no-network`, `--gpu`/`--no-gpu` and `--env`/`--unset-env`. Because a preset's variables usually come with a grant for the path they name, `cordon` warns when `--env` or `--unset-env` overrides one: the grant stays, and the new value gets none.

## Development

See [DEVELOPMENT.md](./DEVELOPMENT.md) for how to build, run the specs, and understand the internals.

## Contributions, by invitation!

*With apologies*, at this time contributions are *by invitation only* and limited to people I know and see often.

These are early days for _Cordon_ and I am busy with family and work.

At this time I want to work on this at a manageable pace.
