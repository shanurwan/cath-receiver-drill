# ---------- OAuth client credentials, as HMCTS's sender expects ----------
resource "aws_cognito_user_pool" "this" {
  name = var.name
}

resource "aws_cognito_user_pool_domain" "this" {
  domain       = "${var.name}-${data.aws_caller_identity.this.account_id}"
  user_pool_id = aws_cognito_user_pool.this.id
}

resource "aws_cognito_resource_server" "feed" {
  identifier   = "feed"
  name         = "court list feed"
  user_pool_id = aws_cognito_user_pool.this.id
  scope {
    scope_name        = "write"
    scope_description = "Deliver publications"
  }
}

resource "aws_cognito_user_pool_client" "source" {
  name                                 = "court-list-source"
  user_pool_id                         = aws_cognito_user_pool.this.id
  generate_secret                      = true
  allowed_oauth_flows                  = ["client_credentials"]
  allowed_oauth_flows_user_pool_client = true
  allowed_oauth_scopes                 = ["feed/write"]
  access_token_validity                = 60
  token_validity_units { access_token = "minutes" }
  depends_on = [aws_cognito_resource_server.feed]
}

# ---------- HTTP API ----------
resource "aws_apigatewayv2_api" "this" {
  name          = var.name
  protocol_type = "HTTP"
}

resource "aws_apigatewayv2_authorizer" "jwt" {
  api_id           = aws_apigatewayv2_api.this.id
  name             = "source-token"
  authorizer_type  = "JWT"
  identity_sources = ["$request.header.Authorization"]
  jwt_configuration {
    issuer   = "https://${aws_cognito_user_pool.this.endpoint}"
    audience = [aws_cognito_user_pool_client.source.id]
  }
}

locals {
  receivers = {
    storefirst = aws_lambda_function.intake
    inapp      = aws_lambda_function.inapp
  }
  routes = merge([for r, _ in local.receivers : {
    "${r}-post"   = { receiver = r, key = "POST /${r}/publications" }
    "${r}-get"    = { receiver = r, key = "GET /${r}/publications" }
    "${r}-put"    = { receiver = r, key = "PUT /${r}/publications/{publicationId}" }
    "${r}-delete" = { receiver = r, key = "DELETE /${r}/publications/{publicationId}" }
  }]...)
}

resource "aws_apigatewayv2_integration" "fn" {
  for_each               = local.receivers
  api_id                 = aws_apigatewayv2_api.this.id
  integration_type       = "AWS_PROXY"
  integration_uri        = each.value.invoke_arn
  payload_format_version = "2.0"
  timeout_milliseconds   = 15000
}

resource "aws_apigatewayv2_route" "this" {
  for_each             = local.routes
  api_id               = aws_apigatewayv2_api.this.id
  route_key            = each.value.key
  target               = "integrations/${aws_apigatewayv2_integration.fn[each.value.receiver].id}"
  authorization_type   = "JWT"
  authorizer_id        = aws_apigatewayv2_authorizer.jwt.id
  authorization_scopes = ["feed/write"]
}

resource "aws_cloudwatch_log_group" "api" {
  name              = "/aws/apigateway/${var.name}"
  retention_in_days = 14
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.this.id
  name        = "$default"
  auto_deploy = true
  default_route_settings {
    throttling_burst_limit = 200
    throttling_rate_limit  = 100
  }
  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api.arn
    format = jsonencode({
      requestId         = "$context.requestId", time = "$context.requestTime", epochS = "$context.requestTimeEpoch",
      method            = "$context.httpMethod", path = "$context.path",
      route             = "$context.routeKey", status = "$context.status", latencyMs = "$context.responseLatency",
      integrationStatus = "$context.integrationStatus", error = "$context.integrationErrorMessage"
    })
  }
}

resource "aws_lambda_permission" "api" {
  for_each      = local.receivers
  statement_id  = "api"
  action        = "lambda:InvokeFunction"
  function_name = each.value.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.this.execution_arn}/*/*"
}
