# Class Agent::Sessions::AmbiguousSession <a id="class-Agent-Sessions-AmbiguousSession"></a>

|  |  |
| --- | --- |
| **Inherits** | [Agent::Sessions::Error](Error.md) |
| **Defined in** | lib/agent/sessions/ambiguous_session.rb |

Agent::Sessions.find matched more than one session. Raised rather than picking
one, because the wrong session read silently is worse than a question.
candidates holds every match, so a caller can show them.

## Attributes
### `candidates` [R] <a id="attribute-i-candidates"></a> <a id="candidates-instance_method"></a>
Returns the value of attribute candidates.

## Public Instance Methods
### `initialize(message = nil, candidates: [])` <a id="method-i-initialize"></a> <a id="initialize-instance_method"></a>
- **@return** [AmbiguousSession] a new instance of AmbiguousSession
