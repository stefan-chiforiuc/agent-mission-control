package sdlc.pr_test

import rego.v1

import data.sdlc.pr

cfg(p) := {"profile": p, "agent_accounts": ["bot"], "break_glass_users": ["alice"], "sensitive_paths": ["policy/"]}

base := {"author": "bob", "approvals": [], "checks": [], "changed_paths": [], "code_owner_approved": true, "hours_since_last_push": 100}

test_team_needs_two if {
	d := pr.deny with input as {"config": cfg("team"), "pr": object.union(base, {"approvals": [{"user": "carol"}]})} with data.profiles as data.profiles
	count(d) > 0
}

test_team_two_ok if {
	d := pr.deny with input as {"config": cfg("team"), "pr": object.union(base, {"approvals": [{"user": "carol"}, {"user": "dave"}]})}
	count(d) == 0
}

test_agent_approval_ignored if {
	d := pr.deny with input as {"config": cfg("small"), "pr": object.union(base, {"approvals": [{"user": "bot"}]})}
	count(d) > 0
}

test_author_cannot_self_approve_small if {
	d := pr.deny with input as {"config": cfg("small"), "pr": object.union(base, {"approvals": [{"user": "bob"}]})}
	count(d) > 0
}

test_solo_delay if {
	d := pr.deny with input as {"config": cfg("solo"), "pr": object.union(base, {"approvals": [{"user": "bob"}], "hours_since_last_push": 1})}
	count(d) > 0
}

test_solo_after_delay_ok if {
	d := pr.deny with input as {"config": cfg("solo"), "pr": object.union(base, {"approvals": [{"user": "bob"}]})}
	count(d) == 0
}

test_break_glass_human_ok if {
	d := pr.deny with input as {"config": cfg("team"), "pr": object.union(base, {"break_glass": {"requested": true, "invoker": "alice", "reason": "outage"}})}
	count(d) == 0
}

test_break_glass_agent_denied if {
	d := pr.deny with input as {"config": cfg("team"), "pr": object.union(base, {"break_glass": {"requested": true, "invoker": "bot", "reason": "x"}})}
	count(d) > 0
}

test_failed_check_not_bypassed_by_break_glass if {
	d := pr.deny with input as {"config": cfg("team"), "pr": object.union(base, {"checks": [{"name": "secrets", "required": true, "status": "failure"}], "break_glass": {"requested": true, "invoker": "alice", "reason": "outage"}})}
	count(d) > 0
}

test_sensitive_path_needs_owner if {
	d := pr.deny with input as {"config": cfg("small"), "pr": object.union(base, {"approvals": [{"user": "carol"}], "changed_paths": ["policy/x.rego"], "code_owner_approved": false})}
	count(d) > 0
}

test_sensitive_path_with_owner_ok if {
	d := pr.deny with input as {"config": cfg("small"), "pr": object.union(base, {"approvals": [{"user": "carol"}], "changed_paths": ["policy/x.rego"], "code_owner_approved": true})}
	count(d) == 0
}

test_pending_required_check_denied if {
	d := pr.deny with input as {"config": cfg("small"), "pr": object.union(base, {"approvals": [{"user": "carol"}], "checks": [{"name": "tests", "required": true, "status": "pending"}]})}
	count(d) > 0
}

unavail := [{"name": "tests", "required": true, "status": "unavailable"}]

good_gates := {"result": "PASS", "strict": true, "sha": "abc"}

with_head(extra) := object.union(object.union(base, {"head_sha": "abc"}), extra)

test_unavailable_without_evidence_denied if {
	d := pr.deny with input as {"config": cfg("small"), "pr": with_head({"approvals": [{"user": "carol"}], "checks": unavail})}
	count(d) > 0
}

test_unavailable_with_strict_gates_ok_and_audited if {
	i := {"config": cfg("small"), "pr": with_head({"approvals": [{"user": "carol"}], "checks": unavail, "local_gates": good_gates})}
	d := pr.deny with input as i
	a := pr.audit with input as i
	count(d) == 0
	count(a) == 1
}

test_unavailable_needs_human_approvals_too if {
	d := pr.deny with input as {"config": cfg("team"), "pr": with_head({"approvals": [{"user": "carol"}], "checks": unavail, "local_gates": good_gates})}
	count(d) > 0
}

test_unavailable_non_strict_attestation_denied if {
	g := object.union(good_gates, {"strict": false})
	d := pr.deny with input as {"config": cfg("small"), "pr": with_head({"approvals": [{"user": "carol"}], "checks": unavail, "local_gates": g})}
	count(d) > 0
}

test_unavailable_stale_sha_denied if {
	g := object.union(good_gates, {"sha": "old"})
	d := pr.deny with input as {"config": cfg("small"), "pr": with_head({"approvals": [{"user": "carol"}], "checks": unavail, "local_gates": g})}
	count(d) > 0
}

test_unavailable_non_boolean_strict_denied if {
	g := object.union(good_gates, {"strict": "true"})
	d := pr.deny with input as {"config": cfg("small"), "pr": with_head({"approvals": [{"user": "carol"}], "checks": unavail, "local_gates": g})}
	count(d) > 0
}

test_break_glass_does_not_waive_unavailable_evidence if {
	d := pr.deny with input as {"config": cfg("team"), "pr": with_head({"checks": unavail, "break_glass": {"requested": true, "invoker": "alice", "reason": "outage"}})}
	count(d) > 0
}

test_failure_not_bypassed_by_gates_evidence if {
	checks := [{"name": "tests", "required": true, "status": "failure"}]
	d := pr.deny with input as {"config": cfg("small"), "pr": with_head({"approvals": [{"user": "carol"}], "checks": checks, "local_gates": good_gates})}
	count(d) > 0
}

test_failure_beside_unavailable_still_denied if {
	checks := [{"name": "tests", "required": true, "status": "unavailable"}, {"name": "secrets", "required": true, "status": "failure"}]
	d := pr.deny with input as {"config": cfg("small"), "pr": with_head({"approvals": [{"user": "carol"}], "checks": checks, "local_gates": good_gates})}
	count(d) > 0
}

test_break_glass_is_audited if {
	i := {"config": cfg("team"), "pr": with_head({"break_glass": {"requested": true, "invoker": "alice", "reason": "outage"}})}
	a := pr.audit with input as i
	count(a) == 1
}
