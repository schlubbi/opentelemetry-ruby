# frozen_string_literal: true

# Copyright The OpenTelemetry Authors
#
# SPDX-License-Identifier: Apache-2.0

# Code generator that reads protobuf descriptors from the descriptor pool
# and emits optimized Ruby binary encoders.
#
# Usage:
#   ruby proto/generate_fast_encoders.rb
#
# This generates fast_encoders.rb which encodes protobuf messages directly
# to binary wire format, bypassing google-protobuf's Ruby object creation.
# Field numbers and types are read from the descriptor pool, so the generated
# code stays in sync with the .proto definitions.

$LOAD_PATH.unshift(File.join(__dir__, '..', 'lib'))

require 'google/protobuf'

# Load the proto descriptors
require 'opentelemetry/proto/common/v1/common_pb'
require 'opentelemetry/proto/resource/v1/resource_pb'
require 'opentelemetry/proto/trace/v1/trace_pb'
require 'opentelemetry/proto/collector/trace/v1/trace_service_pb'

module ProtoCodeGen
  POOL = Google::Protobuf::DescriptorPool.generated_pool

  WIRE_TYPE = {
    double: 1, float: 5,
    int64: 0, uint64: 0, int32: 0, uint32: 0, sint32: 0, sint64: 0,
    fixed64: 1, sfixed64: 1, fixed32: 5, sfixed32: 5,
    bool: 0, string: 2, bytes: 2, message: 2, enum: 0,
  }.freeze

  # Collect field info from a descriptor
  def self.fields_for(message_name)
    desc = POOL.lookup(message_name)
    raise "Unknown message: #{message_name}" unless desc

    fields = []
    desc.each do |f|
      fields << {
        name: f.name,
        number: f.number,
        type: f.type,
        label: f.label,
        wire_type: WIRE_TYPE[f.type],
        submsg_name: (f.submsg_name rescue nil),
      }
    end
    fields.sort_by { |f| f[:number] }
  end

  # Generate a write_field call for a scalar field
  def self.scalar_write(field, value_expr, buf: 'buf')
    num = field[:number]
    case field[:type]
    when :string, :bytes
      "#{buf} << #{tag_byte(num, 2)}; append_varint(#{buf}, #{value_expr}.bytesize); #{buf} << #{value_expr}"
    when :fixed64
      "#{buf} << #{tag_byte(num, 1)}; #{buf} << [#{value_expr}].pack('Q<')"
    when :fixed32
      "#{buf} << #{tag_byte(num, 5)}; #{buf} << [#{value_expr}].pack('V')"
    when :uint32, :int32, :int64, :uint64, :enum
      "#{buf} << #{tag_byte(num, 0)}; append_varint(#{buf}, #{value_expr})"
    when :bool
      "#{buf} << #{tag_byte(num, 0)}; #{buf} << (#{value_expr} ? 1 : 0)"
    when :double
      "#{buf} << #{tag_byte(num, 1)}; #{buf} << [#{value_expr}].pack('E')"
    when :float
      "#{buf} << #{tag_byte(num, 5)}; #{buf} << [#{value_expr}].pack('e')"
    end
  end

  def self.tag_byte(field_number, wire_type)
    val = (field_number << 3) | wire_type
    if val < 128
      "0x#{val.to_s(16).rjust(2, '0')}"
    else
      # Multi-byte varint tag
      bytes = []
      n = val
      while n > 0x7f
        bytes << ((n & 0x7f) | 0x80)
        n >>= 7
      end
      bytes << n
      bytes.map { |b| "0x#{b.to_s(16).rjust(2, '0')}" }.join(' << ')
    end
  end

  def self.tag_comment(field)
    "# field #{field[:number]}: #{field[:name]} (#{field[:type]}#{field[:label] == :repeated ? ', repeated' : ''})"
  end
end

# ---- Generate the encoder module ----

fields = {
  export_request: ProtoCodeGen.fields_for('opentelemetry.proto.collector.trace.v1.ExportTraceServiceRequest'),
  resource_spans: ProtoCodeGen.fields_for('opentelemetry.proto.trace.v1.ResourceSpans'),
  resource:       ProtoCodeGen.fields_for('opentelemetry.proto.resource.v1.Resource'),
  scope_spans:    ProtoCodeGen.fields_for('opentelemetry.proto.trace.v1.ScopeSpans'),
  scope:          ProtoCodeGen.fields_for('opentelemetry.proto.common.v1.InstrumentationScope'),
  span:           ProtoCodeGen.fields_for('opentelemetry.proto.trace.v1.Span'),
  event:          ProtoCodeGen.fields_for('opentelemetry.proto.trace.v1.Span.Event'),
  link:           ProtoCodeGen.fields_for('opentelemetry.proto.trace.v1.Span.Link'),
  status:         ProtoCodeGen.fields_for('opentelemetry.proto.trace.v1.Status'),
  key_value:      ProtoCodeGen.fields_for('opentelemetry.proto.common.v1.KeyValue'),
  any_value:      ProtoCodeGen.fields_for('opentelemetry.proto.common.v1.AnyValue'),
}

# Print field numbers for documentation
puts "# Proto field numbers (from descriptor pool):"
fields.each do |msg, ff|
  puts "#   #{msg}:"
  ff.each { |f| puts "#     #{f[:name]}: field #{f[:number]} (#{f[:type]}#{f[:label] == :repeated ? ', repeated' : ''})" }
end

# Build the lookup for field numbers we need
span_fields = fields[:span].each_with_object({}) { |f, h| h[f[:name].to_sym] = f }
event_fields = fields[:event].each_with_object({}) { |f, h| h[f[:name].to_sym] = f }
link_fields = fields[:link].each_with_object({}) { |f, h| h[f[:name].to_sym] = f }
status_fields = fields[:status].each_with_object({}) { |f, h| h[f[:name].to_sym] = f }
kv_fields = fields[:key_value].each_with_object({}) { |f, h| h[f[:name].to_sym] = f }
av_fields = fields[:any_value].each_with_object({}) { |f, h| h[f[:name].to_sym] = f }
resource_fields = fields[:resource].each_with_object({}) { |f, h| h[f[:name].to_sym] = f }
scope_fields = fields[:scope].each_with_object({}) { |f, h| h[f[:name].to_sym] = f }
rs_fields = fields[:resource_spans].each_with_object({}) { |f, h| h[f[:name].to_sym] = f }
ss_fields = fields[:scope_spans].each_with_object({}) { |f, h| h[f[:name].to_sym] = f }
req_fields = fields[:export_request].each_with_object({}) { |f, h| h[f[:name].to_sym] = f }

# Helper: generate tag constant
def ftag(f, wire_type_override = nil)
  wt = wire_type_override || ProtoCodeGen::WIRE_TYPE[f[:type]]
  val = (f[:number] << 3) | wt
  "0x#{val.to_s(16).rjust(2, '0')}"
end

# Helper: generate submessage write (tag + length + data)
def submsg_tag(f)
  ftag(f, 2) # wire type 2 = length-delimited
end

output = <<~RUBY
  # frozen_string_literal: true

  # Copyright The OpenTelemetry Authors
  #
  # SPDX-License-Identifier: Apache-2.0

  # DO NOT EDIT — generated by proto/generate_fast_encoders.rb
  # Regenerate with: cd exporter/otlp && ruby proto/generate_fast_encoders.rb
  #
  # This module encodes OTLP protobuf messages directly to binary wire format,
  # bypassing google-protobuf's Ruby object creation (Arena, Message, kwargs Hash).
  # Field numbers and wire types are derived from the protobuf descriptor pool
  # at generation time.
  #
  # Proto sources:
  #   opentelemetry/proto/trace/v1/trace.proto
  #   opentelemetry/proto/common/v1/common.proto
  #   opentelemetry/proto/resource/v1/resource.proto
  #   opentelemetry/proto/collector/trace/v1/trace_service.proto
  #
  # Generated field numbers:
#{fields.flat_map { |msg, ff| ["  #   #{msg}:"] + ff.map { |f| "  #     #{f[:name]}: #{f[:number]} (#{f[:type]})" } }.join("\n")}

  module OpenTelemetry
    module Exporter
      module OTLP
        module FastEncoder # rubocop:disable Metrics/ModuleLength
          module_function

          # ---- Protobuf varint encoding ----

          def append_varint(buf, n)
            while n > 0x7f
              buf << ((n & 0x7f) | 0x80)
              n >>= 7
            end
            buf << n
          end

          def varint_size(n)
            return 1 if n <= 0x7f
            return 2 if n <= 0x3fff
            return 3 if n <= 0x1fffff
            return 4 if n <= 0xfffffff
            return 5 if n <= 0x7ffffffff
            s = 5
            n >>= 35
            while n > 0
              n >>= 7
              s += 1
            end
            s
          end

          def append_submessage(buf, field_tag, sub_buf)
            buf << field_tag
            append_varint(buf, sub_buf.bytesize)
            buf << sub_buf
          end

          # ---- AnyValue (oneof, dispatched by Ruby type) ----
          # Proto: opentelemetry.proto.common.v1.AnyValue
          # Fields: string_value(#{av_fields[:string_value][:number]}), bool_value(#{av_fields[:bool_value][:number]}), int_value(#{av_fields[:int_value][:number]}), double_value(#{av_fields[:double_value][:number]}), array_value(#{av_fields[:array_value][:number]})

          def any_value_size(value)
            case value
            when String
              bs = value.bytesize
              1 + varint_size(bs) + bs
            when true, false then 2
            when Integer
              v = value >= 0 ? value : (value + (1 << 64))
              1 + varint_size(v)
            when Float then 9
            when Array
              inner = 0
              value.each do |elem|
                es = any_value_size(elem)
                inner += 1 + varint_size(es) + es
              end
              1 + varint_size(inner) + inner
            else
              s = value.to_s.bytesize
              1 + varint_size(s) + s
            end
          end

          def append_any_value(buf, value) # rubocop:disable Metrics/CyclomaticComplexity, Metrics/MethodLength
            case value
            when String
              buf << #{ftag(av_fields[:string_value])} # string_value
              if value.encoding == Encoding::UTF_8
                append_varint(buf, value.bytesize)
                buf << value
              else
                str = value.encode('UTF-8')
                append_varint(buf, str.bytesize)
                buf << str
              end
            when true  then buf << #{ftag(av_fields[:bool_value])} << 0x01 # bool_value = true
            when false then buf << #{ftag(av_fields[:bool_value])} << 0x00 # bool_value = false
            when Integer
              v = value >= 0 ? value : (value + (1 << 64))
              buf << #{ftag(av_fields[:int_value])} # int_value
              append_varint(buf, v)
            when Float
              buf << #{ftag(av_fields[:double_value], 1)} # double_value (fixed64)
              buf << [value].pack('E')
            when Array
              inner_size = 0
              value.each do |elem|
                es = any_value_size(elem)
                inner_size += 1 + varint_size(es) + es
              end
              buf << #{ftag(av_fields[:array_value])} # array_value
              append_varint(buf, inner_size)
              value.each do |elem|
                es = any_value_size(elem)
                buf << #{ftag({number: 1}, 2)} # ArrayValue.values (field 1)
                append_varint(buf, es)
                append_any_value(buf, elem)
              end
            else
              s = value.to_s
              buf << #{ftag(av_fields[:string_value])}
              append_varint(buf, s.bytesize)
              buf << s
            end
          end

          # ---- KeyValue ----
          # Proto: opentelemetry.proto.common.v1.KeyValue
          # key(#{kv_fields[:key][:number]}), value(#{kv_fields[:value][:number]})

          def key_value_size(key_bytesize, value)
            avs = any_value_size(value)
            1 + varint_size(key_bytesize) + key_bytesize +
              1 + varint_size(avs) + avs
          end

          def append_key_value(buf, parent_tag, key, value)
            kbs = key.bytesize
            kvs = key_value_size(kbs, value)
            pos = buf.bytesize
            buf << parent_tag
            append_varint(buf, kvs)
            buf << #{ftag(kv_fields[:key])} # key
            append_varint(buf, kbs)
            buf << key
            avs = any_value_size(value)
            buf << #{ftag(kv_fields[:value])} # value (AnyValue submessage)
            append_varint(buf, avs)
            append_any_value(buf, value)
          rescue Encoding::UndefinedConversionError => e
            buf.replace(buf.byteslice(0, pos))
            encoded_value = value.encode('UTF-8', invalid: :replace, undef: :replace, replace: "\\u{FFFD}")
            OpenTelemetry.handle_error(exception: e, message: "encoding error for key \#{key} and value \#{encoded_value}")
            append_key_value(buf, parent_tag, key, 'Encoding Error')
          end

          # ---- Status ----
          # Proto: opentelemetry.proto.trace.v1.Status
          # message(#{status_fields[:message][:number]}), code(#{status_fields[:code][:number]})

          STATUS_CODE_OK = #{status_fields[:code][:number] > 0 ? 1 : 'ERROR'}
          STATUS_CODE_ERROR = 2

          def append_status(buf, status, status_code_map)
            code = status_code_map[status.code] || 0
            desc = status.description
            if desc && !desc.empty?
              st_buf = String.new(encoding: Encoding::BINARY, capacity: 32)
              st_buf << #{ftag(status_fields[:message])} # message
              append_varint(st_buf, desc.bytesize)
              st_buf << desc
              if code > 0
                st_buf << #{ftag(status_fields[:code])} # code
                append_varint(st_buf, code)
              end
              append_submessage(buf, #{submsg_tag(span_fields[:status])}, st_buf) # Span.status
            elsif code > 0
              code_size = 1 + varint_size(code)
              buf << #{submsg_tag(span_fields[:status])} # Span.status
              append_varint(buf, code_size)
              buf << #{ftag(status_fields[:code])} # code
              append_varint(buf, code)
            end
          end

          # ---- Span ----
          # Proto: opentelemetry.proto.trace.v1.Span
          # Generated from descriptor — field numbers are NOT hardcoded by humans

          SPAN_KIND_MAP = { internal: 1, server: 2, client: 3, producer: 4, consumer: 5 }.freeze
          STATUS_CODE_MAP = {
            OpenTelemetry::Trace::Status::OK => 1,
            OpenTelemetry::Trace::Status::ERROR => 2
          }.freeze
          SPAN_FLAGS_HAS_REMOTE = 0x100
          SPAN_FLAGS_IS_REMOTE = 0x200
          INVALID_SPAN_ID = OpenTelemetry::Trace::INVALID_SPAN_ID

          # Pre-computed tag bytes for repeated fields
          SPAN_ATTR_TAG = #{submsg_tag(span_fields[:attributes])}.chr.b.freeze    # Span.attributes
          EVENT_ATTR_TAG = #{submsg_tag(event_fields[:attributes])}.chr.b.freeze   # Event.attributes
          LINK_ATTR_TAG = #{submsg_tag(link_fields[:attributes])}.chr.b.freeze     # Link.attributes
          RESOURCE_ATTR_TAG = #{submsg_tag(resource_fields[:attributes])}.chr.b.freeze # Resource.attributes

          def encode_span(buf, sd, span_buf) # rubocop:disable Metrics/MethodLength, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
            #{ProtoCodeGen.tag_comment(span_fields[:trace_id])}
            buf_f = span_buf
            buf_f << #{ftag(span_fields[:trace_id])}; append_varint(buf_f, sd.trace_id.bytesize); buf_f << sd.trace_id

            #{ProtoCodeGen.tag_comment(span_fields[:span_id])}
            buf_f << #{ftag(span_fields[:span_id])}; append_varint(buf_f, sd.span_id.bytesize); buf_f << sd.span_id

            #{ProtoCodeGen.tag_comment(span_fields[:trace_state])}
            ts_str = sd.tracestate.to_s
            unless ts_str.empty?
              buf_f << #{ftag(span_fields[:trace_state])}; append_varint(buf_f, ts_str.bytesize); buf_f << ts_str
            end

            #{ProtoCodeGen.tag_comment(span_fields[:parent_span_id])}
            psid = sd.parent_span_id
            if psid != INVALID_SPAN_ID
              buf_f << #{ftag(span_fields[:parent_span_id])}; append_varint(buf_f, psid.bytesize); buf_f << psid
            end

            #{ProtoCodeGen.tag_comment(span_fields[:name])}
            buf_f << #{ftag(span_fields[:name])}; append_varint(buf_f, sd.name.bytesize); buf_f << sd.name

            #{ProtoCodeGen.tag_comment(span_fields[:kind])}
            kind_val = SPAN_KIND_MAP[sd.kind] || 0
            if kind_val > 0
              buf_f << #{ftag(span_fields[:kind])}; append_varint(buf_f, kind_val)
            end

            #{ProtoCodeGen.tag_comment(span_fields[:start_time_unix_nano])}
            buf_f << #{ftag(span_fields[:start_time_unix_nano], 1)}; buf_f << [sd.start_timestamp].pack('Q<')

            #{ProtoCodeGen.tag_comment(span_fields[:end_time_unix_nano])}
            buf_f << #{ftag(span_fields[:end_time_unix_nano], 1)}; buf_f << [sd.end_timestamp].pack('Q<')

            #{ProtoCodeGen.tag_comment(span_fields[:attributes])}
            sd.attributes&.each { |k, v| append_key_value(buf_f, SPAN_ATTR_TAG, k, v) }

            #{ProtoCodeGen.tag_comment(span_fields[:dropped_attributes_count])}
            dac = sd.total_recorded_attributes - (sd.attributes&.size || 0)
            if dac > 0
              buf_f << #{ftag(span_fields[:dropped_attributes_count])}; append_varint(buf_f, dac)
            end

            #{ProtoCodeGen.tag_comment(span_fields[:events])}
            sd.events&.each do |event|
              ev_buf = String.new(encoding: Encoding::BINARY, capacity: 128)
              ev_buf << #{ftag(event_fields[:time_unix_nano], 1)}; ev_buf << [event.timestamp].pack('Q<')
              ev_buf << #{ftag(event_fields[:name])}; append_varint(ev_buf, event.name.bytesize); ev_buf << event.name
              event.attributes&.each { |k, v| append_key_value(ev_buf, EVENT_ATTR_TAG, k, v) }
              append_submessage(buf_f, #{submsg_tag(span_fields[:events])}.chr.b, ev_buf)
            end

            #{ProtoCodeGen.tag_comment(span_fields[:dropped_events_count])}
            dec = sd.total_recorded_events - (sd.events&.size || 0)
            if dec > 0
              buf_f << #{ftag(span_fields[:dropped_events_count])}; append_varint(buf_f, dec)
            end

            #{ProtoCodeGen.tag_comment(span_fields[:links])}
            sd.links&.each do |link|
              lk_buf = String.new(encoding: Encoding::BINARY, capacity: 128)
              sc = link.span_context
              lk_buf << #{ftag(link_fields[:trace_id])}; append_varint(lk_buf, sc.trace_id.bytesize); lk_buf << sc.trace_id
              lk_buf << #{ftag(link_fields[:span_id])}; append_varint(lk_buf, sc.span_id.bytesize); lk_buf << sc.span_id
              lts = sc.tracestate.to_s
              unless lts.empty?
                lk_buf << #{ftag(link_fields[:trace_state])}; append_varint(lk_buf, lts.bytesize); lk_buf << lts
              end
              link.attributes&.each { |k, v| append_key_value(lk_buf, LINK_ATTR_TAG, k, v) }
              lk_flags = (sc.trace_flags.sampled? ? 1 : 0) | SPAN_FLAGS_HAS_REMOTE
              lk_flags |= SPAN_FLAGS_IS_REMOTE if sc.remote?
              lk_buf << #{ftag(link_fields[:flags], 5)}; lk_buf << [lk_flags].pack('V')
              append_submessage(buf_f, #{submsg_tag(span_fields[:links])}.chr.b, lk_buf)
            end

            #{ProtoCodeGen.tag_comment(span_fields[:dropped_links_count])}
            dlc = sd.total_recorded_links - (sd.links&.size || 0)
            if dlc > 0
              buf_f << #{ftag(span_fields[:dropped_links_count])}; append_varint(buf_f, dlc)
            end

            #{ProtoCodeGen.tag_comment(span_fields[:status])}
            append_status(buf_f, sd.status, STATUS_CODE_MAP) if sd.status

            #{ProtoCodeGen.tag_comment(span_fields[:flags])}
            sp_flags = (sd.trace_flags.sampled? ? 1 : 0) | SPAN_FLAGS_HAS_REMOTE
            sp_flags |= SPAN_FLAGS_IS_REMOTE if sd.parent_span_is_remote
            buf_f << #{ftag(span_fields[:flags], 5)}; buf_f << [sp_flags].pack('V')

            # Write span as submessage of ScopeSpans.spans
            append_submessage(buf, #{submsg_tag(ss_fields[:spans])}.chr.b, buf_f)
          end

          # ---- ExportTraceServiceRequest ----

          def encode(span_data) # rubocop:disable Metrics/MethodLength
            grouped = {}
            span_data.each do |sd|
              r = sd.resource
              s = sd.instrumentation_scope
              ((grouped[r] ||= {})[s] ||= []) << sd
            end

            req_buf = String.new(encoding: Encoding::BINARY, capacity: span_data.size * 256)

            grouped.each do |resource, scopes|
              rs_buf = String.new(encoding: Encoding::BINARY, capacity: 1024)

              #{ProtoCodeGen.tag_comment(rs_fields[:resource])}
              res_buf = String.new(encoding: Encoding::BINARY, capacity: 256)
              resource.attribute_enumerator.each { |k, v| append_key_value(res_buf, RESOURCE_ATTR_TAG, k, v) }
              append_submessage(rs_buf, #{submsg_tag(rs_fields[:resource])}.chr.b, res_buf)

              scopes.each do |scope, sds|
                ss_buf = String.new(encoding: Encoding::BINARY, capacity: 512)

                #{ProtoCodeGen.tag_comment(ss_fields[:scope])}
                scope_buf = String.new(encoding: Encoding::BINARY, capacity: 64)
                scope_buf << #{ftag(scope_fields[:name])}; append_varint(scope_buf, scope.name.bytesize); scope_buf << scope.name
                if scope.version && !scope.version.empty?
                  scope_buf << #{ftag(scope_fields[:version])}; append_varint(scope_buf, scope.version.bytesize); scope_buf << scope.version
                end
                append_submessage(ss_buf, #{submsg_tag(ss_fields[:scope])}.chr.b, scope_buf)

                #{ProtoCodeGen.tag_comment(ss_fields[:spans])}
                span_buf = String.new(encoding: Encoding::BINARY, capacity: 512)
                sds.each do |sd|
                  span_buf.clear
                  encode_span(ss_buf, sd, span_buf)
                end

                append_submessage(rs_buf, #{submsg_tag(rs_fields[:scope_spans])}.chr.b, ss_buf)
              end

              #{ProtoCodeGen.tag_comment(req_fields[:resource_spans])}
              append_submessage(req_buf, #{submsg_tag(req_fields[:resource_spans])}.chr.b, rs_buf)
            end

            req_buf
          end
        end
      end
    end
  end
RUBY

output_path = File.join(__dir__, '..', 'lib', 'opentelemetry', 'exporter', 'otlp', 'fast_encoders.rb')
File.write(output_path, output)
puts "Generated #{output_path}"
puts "#{output.lines.count} lines"
