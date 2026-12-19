package main

import rego.v1

base := {"variables": {"region": {"value": "eu-west-2"}, "allow_non_uk_region": {"value": false}}, "resource_changes": []}

with_res(rs) := object.union(base, {"resource_changes": rs})

res(t, after) := {"address": sprintf("%s.x", [t]), "type": t, "change": {"actions": ["create"], "after": after}}

test_london_passes if count(deny) == 0 with input as base

test_other_region_denied if {
	some m in deny with input as object.union(base, {"variables": {"region": {"value": "eu-west-1"}, "allow_non_uk_region": {"value": false}}})
	contains(m, "outside the UK")
}

test_escape_hatch_warns_not_denies if {
	inp := object.union(base, {"variables": {"region": {"value": "ap-southeast-2"}, "allow_non_uk_region": {"value": true}}})
	count(deny) == 0 with input as inp
	count(warn) == 1 with input as inp
}

test_public_db_denied if {
	some m in deny with input as with_res([res("aws_db_instance", {"publicly_accessible": true, "storage_encrypted": true, "iam_database_authentication_enabled": true, "auto_minor_version_upgrade": true})])
	contains(m, "publicly accessible")
}

test_open_ingress_denied if {
	some m in deny with input as with_res([res("aws_security_group", {"ingress": [{"cidr_blocks": ["0.0.0.0/0"]}]})])
	contains(m, "open to the internet")
}

test_route_without_token_denied if {
	some m in deny with input as with_res([res("aws_apigatewayv2_route", {"authorization_type": "NONE"})])
	contains(m, "needs a token")
}

test_wildcard_iam_denied if {
	some m in deny with input as with_res([res("aws_iam_role_policy", {"policy": "{\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"s3:*\",\"Resource\":\"*\"}]}"})])
	contains(m, "wildcard")
}

test_bucket_without_lifecycle_denied if {
	some m in deny with input as with_res([res("aws_s3_bucket", {})])
	contains(m, "lifecycle")
}

test_function_url_denied if {
	some m in deny with input as with_res([res("aws_lambda_function_url", {})])
	contains(m, "authenticated API")
}
