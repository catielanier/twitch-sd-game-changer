require_relative "firebase_listener"
require_relative "scoreboard_state"
require_relative "event_broker"

class RealtimeService
  attr_reader :broker

  def initialize(firebase:, scoreboard:)
    @broker = EventBroker.new(
      {
        connected: false,
        synchronized: false,
        last_updated_at: nil,
        error: nil,
        scoreboard: nil
      }
    )

    @state = ScoreboardState.new(
      broker: @broker,
      presenter: scoreboard.method(:present_snapshot)
    )

    @listener = FirebaseListener.new(
      firebase: firebase,
      path: scoreboard.subscription_path,
      state: @state
    )
  end

  def start!
    @listener.start!
  end

  def running?
    @listener.running?
  end

  def snapshot
    @state.snapshot
  end
end