# Process.new has no option for a process group, and only the child can join
# one in time: between fork and exec. On Unix, Crystal runs `try_replace`
# there, so that is extended to start a group when the starting fiber has
# asked for it (see Cordon::ProcessGroup.start_in_own). Every other process
# starts as usual.
{% begin %}
  {% extensible = flag?(:unix) && Crystal::System::Process.class.methods.any? { |method| method.name == "try_replace" && method.args.size == 6 } %}

  {% if extensible %}
    {% unless LibC.has_method?("setpgid") %}
      lib LibC
        fun setpgid(pid : PidT, pgid : PidT) : Int
      end
    {% end %}

    class Fiber
      # :nodoc:
      property? cordon_starts_process_group = false
    end

    struct Crystal::System::Process
      # Returning, instead of replacing the process, reports errno to the
      # parent as the reason the command could not start.
      private def self.try_replace(prepared_args, envp, input, output, error, chdir)
        if ::Fiber.current.cordon_starts_process_group?
          return if LibC.setpgid(0, 0) != 0
        end
        previous_def
      end
    end
  {% end %}

  module Cordon
    # :nodoc:
    #
    # Starts processes in a process group of their own, so that a signal can
    # reach them together with everything they start, except a process that
    # leaves the group with setsid(2) or setpgid(2).
    module ProcessGroup
      # Whether this build can start process groups. False on Windows, and
      # with a Crystal whose internals no longer match the extension above.
      SUPPORTED = {{ extensible }}

      # Runs the block and returns its value. Each process the current fiber
      # starts in it leads a new group, if SUPPORTED.
      def self.start_in_own(&)
        {% if extensible %}
          begin
            Fiber.current.cordon_starts_process_group = true
            yield
          ensure
            Fiber.current.cordon_starts_process_group = false
          end
        {% else %}
          yield
        {% end %}
      end

      # Sends *signal* to the group *process* was started to lead, also when
      # the process itself has exited. Returns whether anything received it.
      #
      # The kernel doesn't reuse a process ID while a group has that number.
      # So if *process* is gone but its ID is in use, the group ended and the
      # number now belongs to a stranger: nothing is signalled.
      def self.signal(process : ::Process, signal : Signal) : Bool
        {% if extensible %}
          return false if process.terminated? && ::Process.exists?(process.pid)

          LibC.kill(LibC::PidT.new!(-process.pid), signal.value) == 0
        {% else %}
          false
        {% end %}
      end
    end
  end
{% end %}
