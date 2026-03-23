# frozen_string_literal: true

# Copyright The OpenTelemetry Authors
#
# SPDX-License-Identifier: Apache-2.0

module OpenTelemetry
  module SDK
    module Trace
      module Samplers
        # @api private
        #
        # Implements a sampler returning a result with a constant decision.
        class ConstantSampler
          attr_reader :description

          def initialize(decision:, description:)
            @decision = decision
            @description = description
            @default_result = Result.new(decision: @decision, tracestate: OpenTelemetry::Trace::Tracestate::DEFAULT)
          end

          def ==(other)
            @decision == other.decision && @description == other.description
          end

          # @api private
          #
          # See {Samplers}.
          def should_sample?(trace_id:, parent_context:, links:, name:, kind:, attributes:)
            tracestate = OpenTelemetry::Trace.current_span(parent_context).context.tracestate
            if tracestate.equal?(OpenTelemetry::Trace::Tracestate::DEFAULT)
              @default_result
            else
              Result.new(decision: @decision, tracestate: tracestate)
            end
          end

          protected

          attr_reader :decision
        end
      end
    end
  end
end
