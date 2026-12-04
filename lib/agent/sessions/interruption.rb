# frozen_string_literal: true

module Agent
  module Sessions
          # A turn that stopped before it finished. reason is the agent's own word,
          # kept as recorded: Codex defines interrupted, replaced, review_ended and
          # budget_limited (TurnAbortReason, rust-v0.172.0), and may add more.
          # turn_id names the stopped turn where the agent records one.
          Interruption = Data.define(:at, :reason, :turn_id, :raw)
  end
end
