# frozen_string_literal: true

module Agent
  module Sessions
          # Agent::Sessions.find matched more than one session. Raised rather than
          # picking one, because the wrong session read silently is worse than a
          # question. candidates holds every match, so a caller can show them.
          class AmbiguousSession < Error
            attr_reader :candidates

            def initialize(message = nil, candidates: [])
              super(message)
              @candidates = candidates
            end
          end
  end
end
