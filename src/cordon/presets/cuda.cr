module Cordon
  module Preset
    # Read-only access to an NVIDIA CUDA toolkit: the runtime, compiler and
    # math libraries (libcudart, libnvrtc, cuBLAS) a CUDA program loads, which
    # the sandbox otherwise cannot see.
    #
    # Grants no GPU access: pair it with `Policy#allow_gpu`. Sets no
    # environment variables; a program that finds its libraries through
    # LD_LIBRARY_PATH or LIBRARY_PATH gets them from the caller's `env`.
    #
    #   policy = my_policy.merge(Cordon::Preset::Cuda.for_root)
    #   policy.allow_gpu = true
    module Cuda
      DEFAULT_ROOT = "/usr/local/cuda"

      # Returns a policy granting *root* read-only and, when *root* is a
      # symlink such as /usr/local/cuda -> /usr/local/cuda-13.1, the
      # directory it resolves to. Raises PolicyError when *root* does not
      # exist.
      def self.for_root(root : String = DEFAULT_ROOT) : Policy
        raise PolicyError.new("no CUDA toolkit at #{root.inspect}") unless Dir.exists?(root)

        Policy.build do |policy|
          policy.read_only root
          resolved = File.realpath(root)
          policy.read_only resolved unless resolved == File.expand_path(root)
        end
      end

      # Returns the preset for the toolkit at DEFAULT_ROOT on the platform
      # this code is compiled for. Raises PolicyError when it is not
      # installed, and UnsupportedPlatformError off Linux.
      def self.for_current_platform : Policy
        {% if flag?(:linux) %}
          for_root
        {% else %}
          raise UnsupportedPlatformError.new("Preset::Cuda has no preset for this platform")
        {% end %}
      end
    end
  end
end
