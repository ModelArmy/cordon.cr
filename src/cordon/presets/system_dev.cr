module Cordon
  module Preset
    # Read-only access to the operating system's own C and C++ build tools,
    # so a compiler run inside the sandbox can find its helper programs,
    # headers and SDK. Pair it with Preset::System, which grants the
    # compiler binaries in /bin and /usr/bin.
    #
    # Platform-dependent:
    # * Linux: `/etc/alternatives` (how `cc` and `c++` resolve), GCC's
    #   helpers in `/usr/libexec/gcc` (`cc1plus`, `collect2`) and the system
    #   headers in `/usr/include`. Paths absent on this distribution are
    #   skipped.
    # * macOS: the active developer directory's bundle (Xcode.app, or the
    #   Command Line Tools directory), the SDK when it lies outside that
    #   directory, and Xcode's licence record, without which `xcodebuild`
    #   refuses to run. The active developer directory is the one
    #   `xcode-select -p` reports, which honours DEVELOPER_DIR.
    # * Windows: not supported.
    #
    # Grants no write access and sets no environment variables. Compilers
    # that default to a cache under the per-user cache directory (Swift's
    # and clang's module caches) need it redirected to a writable directory
    # on their command line, for example `swiftc -module-cache-path DIR` or
    # `metal -fmodules-cache-path DIR`.
    #
    # The Metal toolchain, which macOS installs as a separate download, is
    # not included.
    #
    #   policy = my_policy
    #     .merge(Cordon::Preset::System.for_current_platform)
    #     .merge(Cordon::Preset::SystemDev.for_current_platform)
    module SystemDev
      LINUX_PATHS = %w[/etc/alternatives /usr/libexec/gcc /usr/include]

      LICENSE_PLIST = "/Library/Preferences/com.apple.dt.Xcode.plist"

      # Returns a policy granting each of *paths* that exists, read-only.
      def self.for_linux(paths : Array(String) = LINUX_PATHS) : Policy
        Policy.build do |policy|
          paths.each do |path|
            policy.read_only path if Dir.exists?(path)
          end
        end
      end

      # Returns a policy granting the bundle that contains *developer_dir*
      # (`/Applications/Xcode.app` for `/Applications/Xcode.app/Contents/Developer`,
      # or *developer_dir* itself when it is not inside an app bundle), *sdk*
      # when it lies outside that bundle, and *license_plist* when it exists.
      def self.for_developer_dir(developer_dir : String, sdk : String,
                                 license_plist : String = LICENSE_PLIST) : Policy
        root = bundle_root(developer_dir)
        Policy.build do |policy|
          policy.read_only root
          policy.read_only sdk unless sdk.starts_with?("#{root}/")
          policy.read_only license_plist if File.exists?(license_plist)
        end
      end

      # Returns the preset for the platform this code is compiled for. On
      # macOS it asks `xcode-select` and `xcrun`, outside the sandbox, on
      # every call, so a change of toolchain applies to the next run.
      # Raises PolicyError when the developer tools are not installed, and
      # UnsupportedPlatformError on Windows.
      def self.for_current_platform : Policy
        {% if flag?(:linux) %}
          for_linux
        {% elsif flag?(:darwin) %}
          for_developer_dir(
            tool_output("xcode-select", "-p"),
            tool_output("xcrun", "--show-sdk-path"))
        {% else %}
          raise UnsupportedPlatformError.new("Preset::SystemDev has no preset for this platform")
        {% end %}
      end

      private def self.bundle_root(developer_dir : String) : String
        index = developer_dir.index(".app/")
        index ? developer_dir[0, index + 4] : developer_dir
      end

      private def self.tool_output(command : String, *args : String) : String
        output = IO::Memory.new
        status = Process.run(command, args.to_a, output: output, error: Process::Redirect::Close)
        text = output.to_s.strip
        if !status.success? || text.empty?
          raise PolicyError.new(
            "Preset::SystemDev could not locate the developer tools: " \
            "`#{command} #{args.join(" ")}` failed. Install them with `xcode-select --install`."
          )
        end
        text
      rescue ex : File::Error
        raise PolicyError.new("Preset::SystemDev could not run `#{command}`: #{ex.message}")
      end
    end
  end
end
