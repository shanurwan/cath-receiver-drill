output "base_url" { value = aws_apigatewayv2_api.this.api_endpoint }
output "token_url" { value = "https://${aws_cognito_user_pool_domain.this.domain}.auth.${var.region}.amazoncognito.com/oauth2/token" }
output "client_id" { value = aws_cognito_user_pool_client.source.id }
output "client_secret" {
  value     = aws_cognito_user_pool_client.source.client_secret
  sensitive = true
}
output "bucket" { value = aws_s3_bucket.raw.id }
output "queue_url" { value = aws_sqs_queue.intake.url }
output "db_identifier" { value = aws_db_instance.this.identifier }
output "db_master_secret_arn" { value = aws_db_instance.this.master_user_secret[0].secret_arn }
output "functions" {
  value = { intake = aws_lambda_function.intake.function_name, worker = aws_lambda_function.worker.function_name,
    ops = aws_lambda_function.ops.function_name, inapp = aws_lambda_function.inapp.function_name, replay = aws_lambda_function.replay.function_name,
  report = aws_lambda_function.report.function_name }
}
output "region" { value = var.region }
