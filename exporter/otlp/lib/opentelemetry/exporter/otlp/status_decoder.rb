# frozen_string_literal: true

# Copyright The OpenTelemetry Authors
#
# SPDX-License-Identifier: Apache-2.0

# Lightweight decoder for google.rpc.Status protobuf messages.
# Replaces the runtime dependency on google-protobuf + googleapis-common-protos-types
# for error response parsing. Only decodes the fields we actually use.
#
# Wire format reference:
#   google.rpc.Status: { int32 code = 1; string message = 2; repeated Any details = 3; }
#   google.protobuf.Any: { string type_url = 1; bytes value = 2; }

module OpenTelemetry
  module Exporter
    module OTLP
      module StatusDecoder
        module_function

        # Decoded status struct
        StatusResult = Struct.new(:code, :message, :details, keyword_init: true)
        DetailResult = Struct.new(:type_url, :value, keyword_init: true)

        # Decode a google.rpc.Status from binary protobuf bytes.
        # Returns a StatusResult with code, message, and details array.
        # On any parse error, raises (caller should rescue).
        def decode(buf)
          buf = buf.b if buf.encoding != Encoding::BINARY
          pos = 0
          code = 0
          message = ''
          details = []

          while pos < buf.bytesize
            tag, pos = read_varint(buf, pos)
            field_number = tag >> 3
            wire_type = tag & 0x07

            case field_number
            when 1 # code: int32 (varint)
              raise 'unexpected wire type for code' unless wire_type == 0

              code, pos = read_varint(buf, pos)
            when 2 # message: string (length-delimited)
              raise 'unexpected wire type for message' unless wire_type == 2

              message, pos = read_length_delimited(buf, pos)
              message = message.force_encoding(Encoding::UTF_8)
            when 3 # details: repeated Any (length-delimited)
              raise 'unexpected wire type for details' unless wire_type == 2

              detail_bytes, pos = read_length_delimited(buf, pos)
              details << decode_any(detail_bytes)
            else
              # Skip unknown fields
              pos = skip_field(buf, pos, wire_type)
            end
          end

          StatusResult.new(code: code, message: message, details: details)
        end

        # Decode a google.protobuf.Any message from bytes.
        def decode_any(buf)
          pos = 0
          type_url = ''
          value = ''.b

          while pos < buf.bytesize
            tag, pos = read_varint(buf, pos)
            field_number = tag >> 3
            wire_type = tag & 0x07

            case field_number
            when 1 # type_url: string
              raise 'unexpected wire type for type_url' unless wire_type == 2

              type_url, pos = read_length_delimited(buf, pos)
              type_url = type_url.force_encoding(Encoding::UTF_8)
            when 2 # value: bytes
              raise 'unexpected wire type for value' unless wire_type == 2

              value, pos = read_length_delimited(buf, pos)
            else
              pos = skip_field(buf, pos, wire_type)
            end
          end

          DetailResult.new(type_url: type_url, value: value)
        end

        def read_varint(buf, pos)
          result = 0
          shift = 0
          loop do
            raise 'truncated varint' if pos >= buf.bytesize

            byte = buf.getbyte(pos)
            pos += 1
            result |= (byte & 0x7f) << shift
            break unless (byte & 0x80) != 0

            shift += 7
          end
          [result, pos]
        end

        def read_length_delimited(buf, pos)
          len, pos = read_varint(buf, pos)
          raise 'truncated length-delimited field' if pos + len > buf.bytesize

          data = buf.byteslice(pos, len)
          [data, pos + len]
        end

        def skip_field(buf, pos, wire_type)
          case wire_type
          when 0 # varint
            _, pos = read_varint(buf, pos)
          when 1 # 64-bit
            pos += 8
          when 2 # length-delimited
            len, pos = read_varint(buf, pos)
            pos += len
          when 5 # 32-bit
            pos += 4
          else
            raise "unknown wire type #{wire_type}"
          end
          pos
        end
      end
    end
  end
end
