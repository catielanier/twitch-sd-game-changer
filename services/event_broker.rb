require "thread"

class EventBroker
  def initialize(initial_state = {})
    @mutex = Mutex.new
    @condition = ConditionVariable.new

    @state = initial_state
    @revision = 0
  end

  def publish(state)
    @mutex.synchronize do
      return @revision if @state == state

      @state = deep_copy(state)
      @revision += 1

      @condition.broadcast

      @revision
    end
  end

  def snapshot
    @mutex.synchronize do
      {
        revision: @revision,
        state: deep_copy(@state)
      }
    end
  end

  def wait_for_update(revision, timeout: 15)
    deadline = monotonic_time + timeout

    @mutex.synchronize do
      while @revision <= revision
        remaining = deadline - monotonic_time

        return nil if remaining <= 0

        @condition.wait(@mutex, remaining)
      end

      {
        revision: @revision,
        state: deep_copy(@state)
      }
    end
  end

  private

  def deep_copy(value)
    Marshal.load(Marshal.dump(value))
  end

  def monotonic_time
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end