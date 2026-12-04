# frozen_string_literal: true

module Agent
  module Sessions
          # One piece of a message. `type` is the normalized vocabulary (design doc §5);
          # everything an agent said that this gem could not classify arrives as
          # :unknown rather than as an exception, and the message's `raw` still holds it.
          #
          # text carries the readable content for :text, :thinking and :tool_result.
          # name and call_id are tool plumbing, nil elsewhere. An :image part has
          # neither — its URL or payload stays in raw, because normalizing an image
          # would mean deciding whether to load it, and reading is stat-cheap by design.
          #
          # error is set only on a :tool_result, and only from a flag the agent
          # recorded: true (the tool failed), false (it recorded success), or nil
          # (this format, or this record, does not say). nil is not false, so test
          # `part.error? == true` when "failed" is the question. It is never guessed
          # from the output text. Added last, with a default, so every existing
          # `Part.new` call keeps working; `to_h` and `==` now include it.
          Part = Data.define(:type, :text, :name, :call_id, :error) do
            def initialize(type:, text: nil, name: nil, call_id: nil, error: nil)
              types = self.class::TYPES
              raise ArgumentError, "part type #{type.inspect} must be one of #{types.join(", ")}" unless types.include?(type)

              super
            end

            # true, false, or nil when not recorded. See the class comment.
            def error? = error
          end
          Part::TYPES = %i[text thinking tool_use tool_result image unknown].freeze
  end
end
