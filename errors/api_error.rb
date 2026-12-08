class ApiError < StandardError
  attr_reader :status, :code

  def initialize(message, status: 500, code: "internal_error")
    super(message)

    @status = status
    @code = code
  end
end