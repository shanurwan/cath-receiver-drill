# Checks on `terraform show -json` of a plan. Run: conftest test --policy policy plan.json
# Each rule names the Cyber Essentials control area it supports. These are technical checks only:
# the certification itself is an assessment of the whole organisation, not of one Terraform plan.
package main

import rego.v1

allowed_regions := {"eu-west-2"}

resources contains r if {
	some r in input.resource_changes
	not "delete" in r.change.actions
}

after(r) := r.change.after

of_type(t) := {r | some r in resources; r.type == t}

# --- data location: court data stays in the UK -----------------------------------------------
deny contains msg if {
	region := input.variables.region.value
	not region in allowed_regions
	not input.variables.allow_non_uk_region.value
	msg := sprintf("region %s is outside the UK", [region])
}

warn contains msg if {
	region := input.variables.region.value
	not region in allowed_regions
	input.variables.allow_non_uk_region.value
	msg := sprintf("allow_non_uk_region is set (%s): synthetic data only", [region])
}

# --- firewalls -----------------------------------------------------------------------------
deny contains msg if {
	some r in of_type("aws_internet_gateway")
	msg := sprintf("%s: no internet gateway; the data path is private", [r.address])
}

deny contains msg if {
	some r in of_type("aws_nat_gateway")
	msg := sprintf("%s: no NAT gateway; functions reach S3 through the gateway endpoint", [r.address])
}

deny contains msg if {
	some r in of_type("aws_security_group")
	some rule in after(r).ingress
	"0.0.0.0/0" in rule.cidr_blocks
	msg := sprintf("%s: ingress open to the internet", [r.address])
}

deny contains msg if {
	some r in of_type("aws_lambda_function_url")
	msg := sprintf("%s: functions are reached only through the authenticated API", [r.address])
}

# --- secure configuration ------------------------------------------------------------------
deny contains msg if {
	some r in of_type("aws_db_instance")
	after(r).publicly_accessible
	msg := sprintf("%s: database must not be publicly accessible", [r.address])
}

deny contains msg if {
	some r in of_type("aws_db_instance")
	not after(r).storage_encrypted
	msg := sprintf("%s: database storage must be encrypted", [r.address])
}

deny contains msg if {
	some r in of_type("aws_db_parameter_group")
	not force_ssl(r)
	msg := sprintf("%s: rds.force_ssl must be 1", [r.address])
}

force_ssl(r) if {
	some p in after(r).parameter
	p.name == "rds.force_ssl"
	p.value == "1"
}

deny contains msg if {
	some r in of_type("aws_s3_bucket_server_side_encryption_configuration")
	some rule in after(r).rule
	some d in rule.apply_server_side_encryption_by_default
	d.sse_algorithm != "aws:kms"
	msg := sprintf("%s: S3 must use KMS encryption", [r.address])
}

deny contains msg if {
	some b in of_type("aws_s3_bucket")
	not has_companion("aws_s3_bucket_public_access_block", b)
	msg := sprintf("%s: needs a public access block", [b.address])
}

deny contains msg if {
	some b in of_type("aws_s3_bucket")
	not has_companion("aws_s3_bucket_server_side_encryption_configuration", b)
	msg := sprintf("%s: needs default encryption", [b.address])
}

deny contains msg if {
	some b in of_type("aws_s3_bucket")
	not has_companion("aws_s3_bucket_lifecycle_configuration", b)
	msg := sprintf("%s: needs a lifecycle rule so old versions do not outlive a deletion", [b.address])
}

# Companion resources reference the bucket by name in config; in a plan the id is unknown, so match by module path.
has_companion(t, b) if {
	some r in of_type(t)
	r.module_address == b.module_address
}

has_companion(t, b) if {
	some r in of_type(t)
	not r.module_address
	not b.module_address
}

deny contains msg if {
	some r in of_type("aws_s3_bucket_public_access_block")
	not all_public_blocks_on(after(r))
	msg := sprintf("%s: all four public access settings must be on", [r.address])
}

all_public_blocks_on(a) if {
	a.block_public_acls
	a.block_public_policy
	a.ignore_public_acls
	a.restrict_public_buckets
}

deny contains msg if {
	some r in of_type("aws_sqs_queue")
	not after(r).sqs_managed_sse_enabled
	not after(r).kms_master_key_id
	msg := sprintf("%s: queue must be encrypted", [r.address])
}

deny contains msg if {
	some r in of_type("aws_kms_key")
	not after(r).enable_key_rotation
	msg := sprintf("%s: key rotation must be on", [r.address])
}

# --- user access control -------------------------------------------------------------------
deny contains msg if {
	some r in of_type("aws_apigatewayv2_route")
	after(r).authorization_type == "NONE"
	msg := sprintf("%s: every route needs a token", [r.address])
}

deny contains msg if {
	some r in of_type("aws_iam_role_policy")
	doc := json.unmarshal(after(r).policy)
	some s in doc.Statement
	s.Effect == "Allow"
	some a in as_list(s.Action)
	endswith(a, ":*")
	msg := sprintf("%s: wildcard action %s", [r.address, a])
}

deny contains msg if {
	some r in of_type("aws_db_instance")
	not after(r).iam_database_authentication_enabled
	msg := sprintf("%s: services sign in with IAM, not stored passwords", [r.address])
}

as_list(x) := x if is_array(x)

as_list(x) := [x] if is_string(x)

# --- patch management ----------------------------------------------------------------------
supported_runtimes := {"python3.12", "python3.13"}

deny contains msg if {
	some r in of_type("aws_lambda_function")
	not after(r).runtime in supported_runtimes
	msg := sprintf("%s: runtime %s is not on the supported list", [r.address, after(r).runtime])
}

deny contains msg if {
	some r in of_type("aws_db_instance")
	not after(r).auto_minor_version_upgrade
	msg := sprintf("%s: minor version upgrades must be automatic", [r.address])
}
