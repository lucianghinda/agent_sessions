# frozen_string_literal: true

module Agent
  module Sessions
    # One user prompt found in an agent's session log.
    Prompt = Data.define(:text, :at, :source)
  end
end
