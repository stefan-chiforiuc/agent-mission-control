# Merge policy. Input: see core/policy/README.md. Evaluate: data.sdlc.pr.deny
package sdlc.pr

import rego.v1

profile := data.profiles[input.config.profile]

is_agent(user) if user in input.config.agent_accounts

human_approvers := {a.user |
	some a in input.pr.approvals
	not is_agent(a.user)
	profile.author_may_approve == true
} | {a.user |
	some a in input.pr.approvals
	not is_agent(a.user)
	a.user != input.pr.author
}

break_glass if {
	input.pr.break_glass.requested
	input.pr.break_glass.invoker in input.config.break_glass_users
	not is_agent(input.pr.break_glass.invoker)
	count(input.pr.break_glass.reason) > 0
}

deny contains msg if {
	not break_glass
	count(human_approvers) < profile.min_human_approvals
	msg := sprintf("needs %d human approval(s), has %d", [profile.min_human_approvals, count(human_approvers)])
}

deny contains msg if {
	not break_glass
	profile.cooling_off_hours > 0
	input.pr.author in human_approvers
	input.pr.hours_since_last_push < profile.cooling_off_hours
	msg := sprintf("solo cooling-off: wait %d h after last push", [profile.cooling_off_hours])
}

deny contains msg if {
	input.pr.break_glass.requested
	not break_glass
	msg := "break-glass invalid: invoker not authorised, is an agent, or no reason given"
}

deny contains msg if {
	some c in input.pr.checks
	c.required
	not c.status in {"success", "unavailable"}
	msg := sprintf("required check failed or pending: %s", [c.name])
}

# CI outage (ADR 0005): unavailable != failed. Needs strict local gate evidence bound to the head SHA.
# Break-glass does NOT waive this: security evidence is never bypassable (principle 10).
gates_ok if {
	input.pr.local_gates.result == "PASS"
	input.pr.local_gates.strict == true
	input.pr.local_gates.sha == input.pr.head_sha
}

deny contains msg if {
	some c in input.pr.checks
	c.required
	c.status == "unavailable"
	not gates_ok
	msg := sprintf("check unavailable and no strict local gate attestation for head sha: %s", [c.name])
}

# Recorded, not blocking: every merge that relied on an unavailable check (or used break-glass).
audit contains msg if {
	some c in input.pr.checks
	c.required
	c.status == "unavailable"
	msg := sprintf("merged with unavailable check: %s (audit issue, review within %d days)", [c.name, object.get(input.config, "break_glass_followup_days", 3)])
}

audit contains msg if {
	break_glass
	msg := sprintf("break-glass by %s: %s", [input.pr.break_glass.invoker, input.pr.break_glass.reason])
}

deny contains msg if {
	some f in input.pr.changed_paths
	some o in input.config.sensitive_paths
	startswith(f, o)
	not input.pr.code_owner_approved
	msg := sprintf("sensitive path %s needs code-owner approval", [f])
}
