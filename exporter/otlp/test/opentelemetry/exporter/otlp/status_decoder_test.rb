# frozen_string_literal: true

# Copyright The OpenTelemetry Authors
#
# SPDX-License-Identifier: Apache-2.0

require 'test_helper'
require 'google/rpc/status_pb'
require 'google/protobuf/wrappers_pb'
require 'google/protobuf/well_known_types'

describe OpenTelemetry::Exporter::OTLP::StatusDecoder do
  it 'decodes a simple status with code and message' do
    status_bytes = ::Google::Rpc::Status.encode(
      ::Google::Rpc::Status.new(code: 2, message: 'something went wrong')
    )

    result = OpenTelemetry::Exporter::OTLP::StatusDecoder.decode(status_bytes)

    _(result.code).must_equal 2
    _(result.message).must_equal 'something went wrong'
    _(result.details).must_be_empty
  end

  it 'decodes status with details (Any messages)' do
    details = [
      ::Google::Protobuf::Any.pack(::Google::Protobuf::StringValue.new(value: 'detail one')),
      ::Google::Protobuf::Any.pack(::Google::Protobuf::Int32Value.new(value: 42))
    ]
    status_bytes = ::Google::Rpc::Status.encode(
      ::Google::Rpc::Status.new(code: 3, message: 'invalid', details: details)
    )

    result = OpenTelemetry::Exporter::OTLP::StatusDecoder.decode(status_bytes)

    _(result.code).must_equal 3
    _(result.message).must_equal 'invalid'
    _(result.details.length).must_equal 2
    _(result.details[0].type_url).must_equal 'type.googleapis.com/google.protobuf.StringValue'
    _(result.details[0].value).wont_be_empty
    _(result.details[1].type_url).must_equal 'type.googleapis.com/google.protobuf.Int32Value'
  end

  it 'decodes empty status' do
    status_bytes = ::Google::Rpc::Status.encode(::Google::Rpc::Status.new)

    result = OpenTelemetry::Exporter::OTLP::StatusDecoder.decode(status_bytes)

    _(result.code).must_equal 0
    _(result.message).must_equal ''
    _(result.details).must_be_empty
  end

  it 'handles truncated input gracefully' do
    _ { OpenTelemetry::Exporter::OTLP::StatusDecoder.decode("\x08") }.must_raise RuntimeError
  end
end
