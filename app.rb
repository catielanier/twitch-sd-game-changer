require "sinatra/base"
require "json"
require "thread"

require_relative "config/settings"
require_relative "errors/api_error"
require_relative "helpers/response_helpers"

require_relative "services/twitch_client"

require_relative "routes/health"
require_relative "routes/twitch"

class WhiffCityAPI < Sinatra::Base
  configure do
    set :bind, Settings.api_host
    set :port, Settings.api_port
    set :server, :puma

    set :show_exceptions, false
    set :raise_errors, false

    set :started_at,
        Process.clock_gettime(Process::CLOCK_MONOTONIC)

    set :twitch_client, nil
    set :twitch_mutex, Mutex.new

    set :validation_thread, nil
    set :validation_mutex, Mutex.new
  end

  helpers ResponseHelpers

  register HealthRoutes
  register TwitchRoutes

  before do
    content_type :json

    headers(
      "Cache-Control" => "no-store",
      "X-Content-Type-Options" => "nosniff"
    )
  end

  error ApiError do
    exception = env["sinatra.error"]

    json_response(
      exception.status,
      {
        status: "error",
        code: exception.code,
        message: exception.message
      }
    )
  end

  error ArgumentError do
    exception = env["sinatra.error"]

    warn "Configuration or argument error: #{exception.class}"

    json_response(
      503,
      {
        status: "error",
        code: "configuration_error",
        message: "Invalid or missing service configuration"
      }
    )
  end

  not_found do
    json_response(
      404,
      {
        status: "error",
        code: "endpoint_not_found",
        message: "Endpoint not found"
      }
    )
  end

  error do
    exception = env["sinatra.error"]

    warn "Internal API error: #{exception.class}"

    json_response(
      500,
      {
        status: "error",
        code: "internal_error",
        message: "Internal service error"
      }
    )
  end

  def self.start_background_services!
    settings.validation_mutex.synchronize do
      return if settings.validation_thread&.alive?

      worker = Thread.new do
        loop do
          begin
            client = settings.twitch_mutex.synchronize do
              if !settings.twitch_client &&
                 File.file?(Settings.twitch_token_file)

                settings.set(
                  :twitch_client,
                  TwitchClient.new
                )
              end

              settings.twitch_client
            end

            client&.validate_session
          rescue ApiError, ArgumentError => e
            warn "Twitch validation: #{e.message}"
          rescue StandardError => e
            warn "Background service error: #{e.class}"
          end

          sleep 60
        end
      end

      set :validation_thread, worker
    end
  end

  if app_file == $PROGRAM_NAME
    start_background_services!
    run!
  end
end