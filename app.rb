require "sinatra/base"
require "json"
require "thread"
require "uri"

require_relative "config/settings"
require_relative "errors/api_error"
require_relative "helpers/response_helpers"

require_relative "services/twitch_client"
require_relative "services/firebase_client"
require_relative "services/scoreboard_service"
require_relative "services/realtime_service"

require_relative "services/startgg/startgg_client"
require_relative "services/startgg/queue_manager"

require_relative "routes/health"
require_relative "routes/twitch"
require_relative "routes/scoreboard"
require_relative "routes/queue"
require_relative "routes/events"

class WhiffCityAPI < Sinatra::Base
  configure do
    unless ["127.0.0.1", "::1", "localhost"].include?(
      Settings.api_host
    )
      raise ArgumentError,
            "Whiff City API must bind to a loopback address"
    end

    set :bind, Settings.api_host
    set :port, Settings.api_port
    set :server, :puma

    set :show_exceptions, false
    set :raise_errors, false

    set :started_at,
        Process.clock_gettime(
          Process::CLOCK_MONOTONIC
        )

    # Twitch

    set :twitch_client, nil
    set :twitch_mutex, Mutex.new

    set :validation_thread, nil
    set :validation_mutex, Mutex.new

    # Firebase

    set :firebase_client, nil
    set :scoreboard_service, nil
    set :firebase_mutex, Mutex.new

    # Real-time services

    set :realtime_service, nil
    set :realtime_mutex, Mutex.new

    # Start.gg queue management

    set :queue_manager, nil
    set :queue_manager_mutex, Mutex.new
  end

  helpers ResponseHelpers

  register HealthRoutes
  register TwitchRoutes
  register ScoreboardRoutes
  register QueueRoutes
  register EventsRoutes

  before do
    content_type :json

    headers(
      "Cache-Control" => "no-store",
      "X-Content-Type-Options" => "nosniff"
    )

    origin = request.env["HTTP_ORIGIN"]

    if origin
      permitted_origins = [
        "http://127.0.0.1:#{Settings.api_port}",
        "http://localhost:#{Settings.api_port}",
        "http://[::1]:#{Settings.api_port}"
      ]

      unless permitted_origins.include?(origin)
        failure(
          "Cross-origin requests are not permitted",
          status_code: 403,
          code: "origin_not_allowed"
        )
      end
    end

    if ["POST", "PUT", "PATCH", "DELETE"].include?(
      request.request_method
    )
      unless request.media_type == "application/json"
        failure(
          "Content-Type must be application/json",
          status_code: 415,
          code: "unsupported_media_type"
        )
      end
    end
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

    warn(
      "Configuration or argument error: " \
      "#{exception.class}"
    )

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
    start_twitch_validation!
    start_realtime_service!
    start_queue_manager!
  end

  def self.start_twitch_validation!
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

          rescue ApiError, ArgumentError => error
            warn "Twitch validation: #{error.message}"

          rescue StandardError => error
            warn(
              "Twitch background service: " \
              "#{error.class}"
            )
          end

          sleep 60
        end
      end

      set :validation_thread, worker
    end
  end

  def self.start_realtime_service!
    settings.realtime_mutex.synchronize do
      return if settings.realtime_service&.running?

      client, scoreboard =
        settings.firebase_mutex.synchronize do
          unless settings.firebase_client
            set :firebase_client,
                FirebaseClient.new
          end

          unless settings.scoreboard_service
            set :scoreboard_service,
                ScoreboardService.new(
                  settings.firebase_client
                )
          end

          [
            settings.firebase_client,
            settings.scoreboard_service
          ]
        end

      realtime = RealtimeService.new(
        firebase: client,
        scoreboard: scoreboard
      )

      set :realtime_service, realtime

      realtime.start!
    end

  rescue ApiError, ArgumentError => error
    warn(
      "Real-time service unavailable: " \
      error.message
    )
  end

  def self.start_queue_manager!
    return unless Settings.startgg_queue_enabled?

    settings.queue_manager_mutex.synchronize do
      return if settings.queue_manager&.running?

      firebase, scoreboard =
        settings.firebase_mutex.synchronize do
          unless settings.firebase_client
            set :firebase_client,
                FirebaseClient.new
          end

          unless settings.scoreboard_service
            set :scoreboard_service,
                ScoreboardService.new(
                  settings.firebase_client
                )
          end

          [
            settings.firebase_client,
            settings.scoreboard_service
          ]
        end

      manager = StartGG::QueueManager.new(
        firebase: firebase,
        scoreboard: scoreboard,
        client: StartGGClient.new
      )

      set :queue_manager, manager

      manager.start!
    end

  rescue ApiError, ArgumentError => error
    warn(
      "Start.gg queue manager unavailable: " \
      error.message
    )
  end

  if app_file == $PROGRAM_NAME
    start_background_services!
    run!
  end
end