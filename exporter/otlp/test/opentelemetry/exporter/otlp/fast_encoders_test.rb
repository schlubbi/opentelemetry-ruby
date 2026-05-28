# frozen_string_literal: true

# Copyright The OpenTelemetry Authors
#
# SPDX-License-Identifier: Apache-2.0

require 'test_helper'

# Load protobuf library (development dependency) for byte-equivalence verification
require 'google/rpc/status_pb'
require 'opentelemetry/proto/common/v1/common_pb'
require 'opentelemetry/proto/resource/v1/resource_pb'
require 'opentelemetry/proto/trace/v1/trace_pb'
require 'opentelemetry/proto/collector/trace/v1/trace_service_pb'

# Verifies that FastEncoder produces byte-identical output to the
# protobuf library. This test guards against proto schema changes —
# if field numbers or types change in the .proto files, this test
# will fail, signaling that the fast encoder needs regeneration:
#
#   cd exporter/otlp && ruby proto/generate_fast_encoders.rb

describe OpenTelemetry::Exporter::OTLP::FastEncoder do
  let(:resource) do
    OpenTelemetry::SDK::Resources::Resource.create(
      'service.name' => 'test-service',
      'service.version' => '1.2.3',
      'deployment.environment' => 'production'
    )
  end
  let(:scope) { OpenTelemetry::SDK::InstrumentationScope.new('test-lib', 'v1.0.0') }
  let(:trace_id) { OpenTelemetry::Trace.generate_trace_id }
  let(:span_id) { OpenTelemetry::Trace.generate_span_id }
  let(:parent_span_id) { OpenTelemetry::Trace.generate_span_id }

  # Encode using the original protobuf library (the "reference" encoder)
  def encode_via_protobuf(span_data_list)
    Opentelemetry::Proto::Collector::Trace::V1::ExportTraceServiceRequest.encode(
      Opentelemetry::Proto::Collector::Trace::V1::ExportTraceServiceRequest.new(
        resource_spans: span_data_list
          .group_by(&:resource)
          .map do |resource, span_datas|
            Opentelemetry::Proto::Trace::V1::ResourceSpans.new(
              resource: Opentelemetry::Proto::Resource::V1::Resource.new(
                attributes: resource.attribute_enumerator.map { |key, value| as_otlp_key_value(key, value) }
              ),
              scope_spans: span_datas
                .group_by(&:instrumentation_scope)
                .map do |il, sds|
                  Opentelemetry::Proto::Trace::V1::ScopeSpans.new(
                    scope: Opentelemetry::Proto::Common::V1::InstrumentationScope.new(
                      name: il.name,
                      version: il.version
                    ),
                    spans: sds.map { |sd| as_otlp_span(sd) }
                  )
                end
            )
          end
      )
    )
  end

  def as_otlp_span(sd)
    Opentelemetry::Proto::Trace::V1::Span.new(
      trace_id: sd.trace_id,
      span_id: sd.span_id,
      trace_state: sd.tracestate.to_s,
      parent_span_id: sd.parent_span_id == OpenTelemetry::Trace::INVALID_SPAN_ID ? nil : sd.parent_span_id,
      name: sd.name,
      kind: as_otlp_span_kind(sd.kind),
      start_time_unix_nano: sd.start_timestamp,
      end_time_unix_nano: sd.end_timestamp,
      attributes: sd.attributes&.map { |k, v| as_otlp_key_value(k, v) },
      dropped_attributes_count: sd.total_recorded_attributes - sd.attributes&.size.to_i,
      events: sd.events&.map do |event|
        Opentelemetry::Proto::Trace::V1::Span::Event.new(
          time_unix_nano: event.timestamp,
          name: event.name,
          attributes: event.attributes&.map { |k, v| as_otlp_key_value(k, v) }
        )
      end,
      dropped_events_count: sd.total_recorded_events - sd.events&.size.to_i,
      links: sd.links&.map do |link|
        Opentelemetry::Proto::Trace::V1::Span::Link.new(
          trace_id: link.span_context.trace_id,
          span_id: link.span_context.span_id,
          trace_state: link.span_context.tracestate.to_s,
          attributes: link.attributes&.map { |k, v| as_otlp_key_value(k, v) },
          flags: build_span_flags(link.span_context.remote?, link.span_context.trace_flags)
        )
      end,
      dropped_links_count: sd.total_recorded_links - sd.links&.size.to_i,
      status: sd.status&.yield_self do |status|
        Opentelemetry::Proto::Trace::V1::Status.new(
          code: as_otlp_status_code(status.code),
          message: status.description
        )
      end,
      flags: build_span_flags(sd.parent_span_is_remote, sd.trace_flags)
    )
  end

  def as_otlp_status_code(code)
    case code
    when OpenTelemetry::Trace::Status::OK then Opentelemetry::Proto::Trace::V1::Status::StatusCode::STATUS_CODE_OK
    when OpenTelemetry::Trace::Status::ERROR then Opentelemetry::Proto::Trace::V1::Status::StatusCode::STATUS_CODE_ERROR
    else Opentelemetry::Proto::Trace::V1::Status::StatusCode::STATUS_CODE_UNSET
    end
  end

  def as_otlp_span_kind(kind)
    case kind
    when :internal then Opentelemetry::Proto::Trace::V1::Span::SpanKind::SPAN_KIND_INTERNAL
    when :server then Opentelemetry::Proto::Trace::V1::Span::SpanKind::SPAN_KIND_SERVER
    when :client then Opentelemetry::Proto::Trace::V1::Span::SpanKind::SPAN_KIND_CLIENT
    when :producer then Opentelemetry::Proto::Trace::V1::Span::SpanKind::SPAN_KIND_PRODUCER
    when :consumer then Opentelemetry::Proto::Trace::V1::Span::SpanKind::SPAN_KIND_CONSUMER
    else Opentelemetry::Proto::Trace::V1::Span::SpanKind::SPAN_KIND_UNSPECIFIED
    end
  end

  def as_otlp_key_value(key, value)
    Opentelemetry::Proto::Common::V1::KeyValue.new(key: key, value: as_otlp_any_value(value))
  end

  def as_otlp_any_value(value)
    result = Opentelemetry::Proto::Common::V1::AnyValue.new
    case value
    when String then result.string_value = value
    when Integer then result.int_value = value
    when Float then result.double_value = value
    when true, false then result.bool_value = value
    when Array
      values = value.map { |element| as_otlp_any_value(element) }
      result.array_value = Opentelemetry::Proto::Common::V1::ArrayValue.new(values: values)
    end
    result
  end

  def build_span_flags(parent_span_is_remote, base_flags)
    base_flags_int = base_flags.sampled? ? 1 : 0
    flags = base_flags_int |
      Opentelemetry::Proto::Trace::V1::SpanFlags::SPAN_FLAGS_CONTEXT_HAS_IS_REMOTE_MASK
    flags |= Opentelemetry::Proto::Trace::V1::SpanFlags::SPAN_FLAGS_CONTEXT_IS_REMOTE_MASK if parent_span_is_remote
    flags
  end

  # Helper to compare via decode (order-independent) since protobuf
  # allows fields in any order
  def assert_proto_equivalent(fast_bytes, proto_bytes)
    fast_decoded = Opentelemetry::Proto::Collector::Trace::V1::ExportTraceServiceRequest.decode(fast_bytes)
    proto_decoded = Opentelemetry::Proto::Collector::Trace::V1::ExportTraceServiceRequest.decode(proto_bytes)
    _(fast_decoded).must_equal(proto_decoded)
  end

  it 'produces equivalent output for simple spans' do
    span_data = OpenTelemetry::TestHelpers.create_span_data(
      name: 'simple-span',
      kind: :internal,
      status: OpenTelemetry::Trace::Status.ok,
      attributes: { 'key' => 'value', 'count' => 42 },
      total_recorded_attributes: 2,
      resource: resource,
      instrumentation_scope: scope,
      trace_id: trace_id,
      span_id: span_id,
    )

    fast_bytes = OpenTelemetry::Exporter::OTLP::FastEncoder.encode([span_data])
    proto_bytes = encode_via_protobuf([span_data])
    assert_proto_equivalent(fast_bytes, proto_bytes)
  end

  it 'produces equivalent output for spans with all attribute types' do
    span_data = OpenTelemetry::TestHelpers.create_span_data(
      name: 'typed-attrs',
      kind: :server,
      status: OpenTelemetry::Trace::Status.error('something failed'),
      attributes: {
        'string' => 'hello',
        'int' => 42,
        'float' => 3.14,
        'bool_true' => true,
        'bool_false' => false,
        'array_int' => [1, 2, 3],
        'array_str' => %w[a b c],
      },
      total_recorded_attributes: 7,
      resource: resource,
      instrumentation_scope: scope,
      trace_id: trace_id,
      span_id: span_id,
      parent_span_id: parent_span_id,
    )

    fast_bytes = OpenTelemetry::Exporter::OTLP::FastEncoder.encode([span_data])
    proto_bytes = encode_via_protobuf([span_data])
    assert_proto_equivalent(fast_bytes, proto_bytes)
  end

  it 'produces equivalent output for spans with events' do
    events = [
      OpenTelemetry::SDK::Trace::Event.new(
        name: 'event-1',
        timestamp: OpenTelemetry::TestHelpers.exportable_timestamp,
        attributes: { 'event.key' => 'event-value' }
      ),
      OpenTelemetry::SDK::Trace::Event.new(
        name: 'event-2',
        timestamp: OpenTelemetry::TestHelpers.exportable_timestamp,
        attributes: { 'count' => 10 }
      ),
    ]

    span_data = OpenTelemetry::TestHelpers.create_span_data(
      name: 'with-events',
      events: events,
      total_recorded_events: events.size,
      resource: resource,
      instrumentation_scope: scope,
      trace_id: trace_id,
    )

    fast_bytes = OpenTelemetry::Exporter::OTLP::FastEncoder.encode([span_data])
    proto_bytes = encode_via_protobuf([span_data])
    assert_proto_equivalent(fast_bytes, proto_bytes)
  end

  it 'produces equivalent output for spans with links' do
    remote_sc = OpenTelemetry::Trace::SpanContext.new(
      trace_id: trace_id, span_id: parent_span_id, remote: true
    )
    local_sc = OpenTelemetry::Trace::SpanContext.new(
      trace_id: trace_id, span_id: OpenTelemetry::Trace.generate_span_id, remote: false
    )
    links = [
      OpenTelemetry::Trace::Link.new(remote_sc, { 'link.key' => 'remote' }),
      OpenTelemetry::Trace::Link.new(local_sc, { 'link.key' => 'local' }),
    ]

    span_data = OpenTelemetry::TestHelpers.create_span_data(
      name: 'with-links',
      links: links,
      total_recorded_links: links.size,
      resource: resource,
      instrumentation_scope: scope,
      trace_id: trace_id,
    )

    fast_bytes = OpenTelemetry::Exporter::OTLP::FastEncoder.encode([span_data])
    proto_bytes = encode_via_protobuf([span_data])
    assert_proto_equivalent(fast_bytes, proto_bytes)
  end

  it 'produces equivalent output for multi-resource batches' do
    resource2 = OpenTelemetry::SDK::Resources::Resource.create('service.name' => 'other-service')
    scope2 = OpenTelemetry::SDK::InstrumentationScope.new('other-lib', 'v2.0.0')

    spans = [
      OpenTelemetry::TestHelpers.create_span_data(name: 'span-1', resource: resource, instrumentation_scope: scope, trace_id: trace_id),
      OpenTelemetry::TestHelpers.create_span_data(name: 'span-2', resource: resource, instrumentation_scope: scope, trace_id: trace_id),
      OpenTelemetry::TestHelpers.create_span_data(name: 'span-3', resource: resource2, instrumentation_scope: scope2, trace_id: trace_id),
    ]

    fast_bytes = OpenTelemetry::Exporter::OTLP::FastEncoder.encode(spans)
    proto_bytes = encode_via_protobuf(spans)
    assert_proto_equivalent(fast_bytes, proto_bytes)
  end

  it 'produces equivalent output for spans with all span kinds' do
    %i[internal server client producer consumer].each do |kind|
      span_data = OpenTelemetry::TestHelpers.create_span_data(
        name: "#{kind}-span", kind: kind, resource: resource,
        instrumentation_scope: scope, trace_id: trace_id
      )

      fast_bytes = OpenTelemetry::Exporter::OTLP::FastEncoder.encode([span_data])
      proto_bytes = encode_via_protobuf([span_data])
      assert_proto_equivalent(fast_bytes, proto_bytes)
    end
  end
end
