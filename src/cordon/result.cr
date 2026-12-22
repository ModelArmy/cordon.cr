module Cordon
  # Result of a sandboxed command execution.
  #
  # A run that was cut short (see Runner#run's *timeout* and *cancel*) still
  # returns everything the command had written, with #timed_out? or
  # #cancelled? set. Its #exit_code is that of the killed command: 137 on
  # Unix, where the command died of SIGKILL.
  struct Result
    getter exit_code : Int32
    getter stdout : String
    getter stderr : String

    def initialize(@exit_code : Int32, @stdout : String, @stderr : String, *,
                   @timed_out : Bool = false, @cancelled : Bool = false,
                   @descendants_remain : Bool = false)
    end

    def success? : Bool
      @exit_code == 0
    end

    # Whether the command was killed for running longer than *timeout*.
    def timed_out? : Bool
      @timed_out
    end

    # Whether the command was killed because its Cancellation was cancelled,
    # or never started because the token already was (#exit_code is then 130).
    def cancelled? : Bool
      @cancelled
    end

    # Whether processes the command started may still be running, after the
    # command was killed. Detected only when they keep the command's output
    # open, which stops the output from closing once the command is gone.
    # Only macOS leaves such processes behind, and only those that left the
    # command's process group, as daemons do: Linux and Windows end the whole
    # tree. Then #exit_code is 137, the status the kill gave the command, as
    # the real one can't be collected while the output stays open.
    def descendants_remain? : Bool
      @descendants_remain
    end

    def to_s(io : IO) : Nil
      io << "#<Cordon::Result exit_code=#{@exit_code} " \
            "stdout=#{@stdout.bytesize}b stderr=#{@stderr.bytesize}b"
      io << " timed_out" if @timed_out
      io << " cancelled" if @cancelled
      io << " descendants_remain" if @descendants_remain
      io << '>'
    end
  end
end
