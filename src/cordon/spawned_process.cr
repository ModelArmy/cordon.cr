module Cordon
  # The running sandboxed command that Runner#spawn yields. A Process whose
  # #wait may be called more than once: the first call waits, later calls
  # return the same status.
  #
  #   Cordon.spawn(["cat"], policy, input: :pipe, output: :pipe) do |process|
  #     process.input.puts "hello"
  #     process.input.close
  #     process.output.gets # => "hello"
  #     process.wait.success?
  #   end
  class SpawnedProcess < ::Process
    @status : ::Process::Status? = nil

    # :nodoc:
    #
    # Whether this process leads a group that ends with it (see
    # Runner#spawn's *kill_descendants*).
    property? leads_group = false

    # Waits for the process to exit, closes its pipes and returns its status.
    def wait : ::Process::Status
      @status ||= super
    end

    # Asks the process to terminate, or kills it if *graceful* is false, as
    # Process#terminate does. Reaches the processes it started too, under
    # Runner#spawn's *kill_descendants*, also once the process has exited.
    def terminate(*, graceful : Bool = true) : Nil
      return super unless leads_group?

      {% unless flag?(:win32) %}
        reached = ProcessGroup.signal(self, graceful ? Signal::TERM : Signal::KILL)
        # A process that moved to another group is only reached directly. A
        # kill can be repeated; a request to terminate should arrive once.
        return if terminated? || (reached && graceful)
      {% end %}
      super
    end

    # Whether #wait has returned.
    def waited? : Bool
      !@status.nil?
    end
  end
end
