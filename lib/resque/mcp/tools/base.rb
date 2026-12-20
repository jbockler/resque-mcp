# frozen_string_literal: true

module Resque
  module Mcp
    module Tools
      # Shared tool helpers: adapter access, response envelopes, meta footer,
      # pagination and size caps (size policy lives here, not in tools).
      class Base < ::MCP::Tool
        LIMIT_MAX = 100
        ARGS_PREVIEW_MAX = 200
        ERROR_TRUNCATE_MAX = 200
        ERROR_MESSAGE_MAX = 1000
        BACKTRACE_DEFAULT_FRAMES = 30
        BACKTRACE_MAX_FRAMES = 200
        ARGS_FULL_MAX = 4096
        RECORD_REMOVED_NOTE = "Failure record deleted; failures after it moved down by one index — " \
          "re-list before using indexes again."

        class << self
          private

          def adapter(server_context)
            server_context.fetch(:adapter)
          end

          def clamp_limit(limit)
            [limit, LIMIT_MAX].min
          end

          # has_more/next_offset default to offset arithmetic; tools whose
          # adapter owns the cursor semantics (failures) pass them in.
          def page_envelope(total:, offset:, limit:, returned:, requested_limit: limit,
            has_more: nil, next_offset: :compute, total_note: nil)
            has_more = offset + returned < total if has_more.nil?
            next_offset = has_more ? offset + returned : nil if next_offset == :compute
            page = {
              total: total, offset: offset, limit: limit, returned: returned,
              has_more: has_more, next_offset: next_offset
            }
            page[:note] = "limit clamped to #{LIMIT_MAX}" if requested_limit > limit
            page[:total_note] = total_note if total_note
            page
          end

          # Both take a Models::Job — raw args are sealed inside it
          # (filtering already applied); these helpers only truncate.
          def args_preview(job)
            truncate_text(JSON.generate(job.filtered_args), ARGS_PREVIEW_MAX)
          end

          def full_args(job)
            args = job.filtered_args
            json = JSON.generate(args)
            (json.length <= ARGS_FULL_MAX) ? args : truncate_text(json, ARGS_FULL_MAX)
          end

          def truncated_error(error)
            error.nil? ? nil : truncate_text(error, ERROR_TRUNCATE_MAX)
          end

          # => [frames, omitted_count]
          def capped_backtrace(frames, limit = BACKTRACE_DEFAULT_FRAMES)
            frames = frames.is_a?(Array) ? frames : []
            limit = [limit, BACKTRACE_MAX_FRAMES].min
            omitted = [frames.size - limit, 0].max
            [frames.first(limit), omitted]
          end

          def truncate_text(text, max)
            return text if text.length <= max
            "#{text[0, max]}… (truncated)"
          end

          def success_response(payload, server_context)
            body = payload.merge(meta: meta_footer(server_context))
            ::MCP::Tool::Response.new(
              [{type: "text", text: JSON.generate(body)}],
              structured_content: body
            )
          end

          def error_response(message)
            ::MCP::Tool::Response.new([{type: "text", text: message}], error: true)
          end

          def meta_footer(server_context)
            {
              environment: server_context[:environment],
              redis: adapter(server_context).redis_identifier
            }
          end
        end
      end
    end
  end
end
