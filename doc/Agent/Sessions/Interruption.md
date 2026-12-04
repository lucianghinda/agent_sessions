# Class Agent::Sessions::Interruption <a id="class-Agent-Sessions-Interruption"></a>

|  |  |
| --- | --- |
| **Inherits** | Data |
| **Defined in** | lib/agent/sessions/interruption.rb |

A turn that stopped before it finished. reason is the agent's own word, kept
as recorded: Codex defines interrupted, replaced, review_ended and
budget_limited (TurnAbortReason, rust-v0.172.0), and may add more. turn_id
names the stopped turn where the agent records one.

## Attributes
### `at` [R] <a id="attribute-i-at"></a> <a id="at-instance_method"></a>
Returns the value of attribute at
- **@return** [Object] the current value of at

### `raw` [R] <a id="attribute-i-raw"></a> <a id="raw-instance_method"></a>
Returns the value of attribute raw
- **@return** [Object] the current value of raw

### `reason` [R] <a id="attribute-i-reason"></a> <a id="reason-instance_method"></a>
Returns the value of attribute reason
- **@return** [Object] the current value of reason

### `turn_id` [R] <a id="attribute-i-turn_id"></a> <a id="turn_id-instance_method"></a>
Returns the value of attribute turn_id
- **@return** [Object] the current value of turn_id
