require "thread"

class FirebaseListener
  INITIAL_BACKOFF = 1
  MAX_BACKOFF = 30

  def initialize(firebase:, path:, state:)
    @firebase = firebase
    @path = path
    @state = state

    @mutex = Mutex.new
    @thread = nil
  end

  def start!
    @mutex.synchronize do
      return if @thread&.alive?

      @thread = Thread.new do
        run
      end
    end
  end

  def running?
    @mutex.synchronize do
      @thread&.alive? || false
    end
  end

  private

  def run
    backoff = INITIAL_BACKOFF

    loop do
      begin
        @state.connecting!

        @firebase.subscribe(@path) do |event, data|
          case event
          when "put", "patch"
            @state.apply(event, data)

            if event == "put" &&
               data["path"] == "/"

              backoff = INITIAL_BACKOFF
            end

          when "keep-alive"
            # The connection is still active.
            # No scoreboard change to publish.
          end
        end

        @state.disconnected!(
          "Firebase stream closed"
        )

      rescue ApiError => e
        warn "Firebase listener: #{e.code}"

        @state.disconnected!(e.message)

      rescue StandardError => e
        warn "Firebase listener: #{e.class}"

        @state.disconnected!(
          "Unexpected Firebase subscription error"
        )
      end

      sleep(backoff + rand * 0.5)

      backoff = [
        backoff * 2,
        MAX_BACKOFF
      ].min
    end
  end
end