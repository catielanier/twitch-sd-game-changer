require "thread"
require "time"

class ScoreboardState
  def initialize(broker:, presenter:)
    @broker = broker
    @presenter = presenter

    @mutex = Mutex.new

    @data = nil
    @connected = false
    @synchronized = false
    @last_updated_at = nil
    @error = nil
  end

  def connecting!
    @mutex.synchronize do
      @connected = false
      @synchronized = false
      @error = nil

      publish!
    end
  end

  def disconnected!(message)
    @mutex.synchronize do
      @connected = false
      @synchronized = false
      @error = message

      publish!
    end
  end

  def apply(event, payload)
    @mutex.synchronize do
      return unless ["put", "patch"].include?(event)

      unless payload.is_a?(Hash) &&
             payload["path"].is_a?(String) &&
             payload.key?("data")

        raise ArgumentError,
              "Invalid Firebase state event"
      end

      path = payload["path"]
      value = payload["data"]

      if event == "put" && path == "/"
        @data = normalize(value)
        @synchronized = true

      elsif @synchronized
        case event
        when "put"
          @data = write_path(
            @data,
            path_segments(path),
            normalize(value)
          )

        when "patch"
          apply_patch!(path, value)
        end

      else
        return
      end

      @connected = true
      @error = nil
      @last_updated_at = Time.now.utc.iso8601

      publish!
    end
  end

  def snapshot
    @broker.snapshot[:state]
  end

  private

  def apply_patch!(path, value)
    unless value.is_a?(Hash)
      raise ArgumentError,
            "Invalid Firebase patch"
    end

    base_path = path_segments(path)

    value.each do |key, child|
      @data = write_path(
        @data,
        base_path + path_segments(key),
        normalize(child)
      )
    end
  end

  def path_segments(path)
    path.to_s.split("/").reject(&:empty?)
  end

  def normalize(value)
    case value
    when Array
      value.each_with_index.each_with_object({}) do |(child, index), result|
        next if child.nil?

        result[index.to_s] = normalize(child)
      end

    when Hash
      value.each_with_object({}) do |(key, child), result|
        next if child.nil?

        result[key.to_s] = normalize(child)
      end

    else
      value
    end
  end

  def write_path(node, segments, value)
    return value if segments.empty?

    key = segments.first
    remaining = segments.drop(1)

    node = node.is_a?(Hash) ? node.dup : {}

    updated_child = write_path(
      node[key],
      remaining,
      value
    )

    if updated_child.nil?
      node.delete(key)
    else
      node[key] = updated_child
    end

    node.empty? ? nil : node
  end

  def restore_arrays(value)
    case value
    when Hash
      if !value.empty? &&
         value.keys.all? { |key| key.match?(/\A(?:0|[1-9]\d*)\z/) }

        indices = value.keys.map(&:to_i)
        max_index = indices.max

        if max_index < value.length * 2
          array = Array.new(max_index + 1)

          value.each do |key, child|
            array[key.to_i] = restore_arrays(child)
          end

          return array
        end
      end

      value.transform_values do |child|
        restore_arrays(child)
      end

    else
      value
    end
  end

  def publish!
    state = {
      connected: @connected,
      synchronized: @synchronized,
      last_updated_at: @last_updated_at,
      error: @error,
      scoreboard: nil
    }

    if @data.is_a?(Hash)
      begin
        state[:scoreboard] = @presenter.call(
          restore_arrays(@data)
        )

      rescue ApiError => e
        state[:error] = e.message
        state[:synchronized] = false
      end

    elsif @synchronized
      state[:error] = "Scoreboard not found"
      state[:synchronized] = false
    end

    @broker.publish(state)
  end
end