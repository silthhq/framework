require "./spec_helper"

private class Boom < Silth::Middleware
  def initialize(@error : Exception)
  end

  def call(ctx : Silth::Context, chain : Silth::Chain) : Nil
    raise @error
  end
end

# The span of a request whose handler raises *error*.
private def span_for(error : Exception) : Silth::Telemetry::Span
  ctx = Silth::Context.new(HTTP::Server::Context.new(HTTP::Request.new("GET", "/"), HTTP::Server::Response.new(IO::Memory.new)))
  span = Silth::Telemetry::Span.new("GET", Silth::Telemetry::Kind::Server, "0" * 32, nil, false)
  Fiber.current.silth_span = span
  stack = [Boom.new(error)] of Silth::Middleware
  Silth::ErrorHandlerMiddleware.new.call(ctx, Silth::Chain.new(stack, ->(ctx : Silth::Context) { ctx.head(204) }))
  span
ensure
  Fiber.current.silth_span = nil
end

describe Silth::Telemetry do
  it "records the exception behind a 500 on the request's span" do
    Silth::Telemetry.record_request_errors
    span = span_for(ArgumentError.new("bad total"))
    span.events.map(&.[0]).should eq(["exception"])
    span.events.first[2]["exception.type"].should eq("ArgumentError")
    span.events.first[2]["exception.message"].should eq("bad total")
    span.status_code.should eq(2)
    span_for(Silth::NotFound.new("nope")).events.should be_empty
  end

  it "identifies the process in the exported resource" do
    resource = JSON.parse(Silth::Telemetry::Exporter.new("http://127.0.0.1:1", "shop").resource)
    ids = resource["attributes"].as_a.select(&.["key"].==("service.instance.id"))
    ids.map(&.["value"]["stringValue"]).should eq([Silth::Telemetry::INSTANCE_ID])
  end

  it "reads headers from OTEL_EXPORTER_OTLP_HEADERS" do
    Silth::Telemetry.env_headers("Authorization=Bearer%20abc, x-team = 1,,broken").should eq({"Authorization" => "Bearer abc", "x-team" => "1"})
    Silth::Telemetry.env_headers("").should be_empty
  end
end
