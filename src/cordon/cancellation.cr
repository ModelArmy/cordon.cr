module Cordon
  # A token that asks a running command to stop. Pass it to Runner#run or
  # Cordon.run as *cancel* and call #cancel from anywhere, such as the
  # handler of the application's own interrupt. The command is killed and
  # the run returns what the command had written, flagged by
  # Result#cancelled?.
  #
  #   token = Cordon::Cancellation.new
  #   Process.on_terminate { token.cancel }
  #   result = Cordon.run(command, policy, cancel: token)
  #   puts result.stdout if result.cancelled?
  #
  # A token stays cancelled for good, and one token may be passed to
  # several runs, each of which stops. A run given a token that is already
  # cancelled starts nothing.
  class Cancellation
    # :nodoc:
    #
    # Closed by #cancel; a run selects on it.
    getter signal = Channel(Nil).new

    # Cancels every run holding this token. Safe to call more than once and
    # from any fiber.
    def cancel : Nil
      @signal.close
    end

    # Whether #cancel has been called.
    def cancelled? : Bool
      @signal.closed?
    end
  end
end
