resource "aws_sns_topic" "alarms" {
  name              = "${var.name}-alarms"
  kms_master_key_id = "alias/aws/sns"
}

resource "aws_sns_topic_subscription" "email" {
  count     = var.alarm_email == "" ? 0 : 1
  topic_arn = aws_sns_topic.alarms.arn
  protocol  = "email"
  endpoint  = var.alarm_email
}

locals {
  alarms = {
    # Something could not be applied after 100 tries: a person has to look.
    dead-letters = { ns = "AWS/SQS", metric = "ApproximateNumberOfMessagesVisible", dims = { QueueName = aws_sqs_queue.dlq.name }, stat = "Maximum", threshold = 0 }
    # The worker is behind: publications are stored but not yet searchable.
    queue-age = { ns = "AWS/SQS", metric = "ApproximateAgeOfOldestMessage", dims = { QueueName = aws_sqs_queue.intake.name }, stat = "Maximum", threshold = 600 }
    # The source is being turned away: after three quick retries it gives up for good.
    intake-errors = { ns = "AWS/Lambda", metric = "Errors", dims = { FunctionName = aws_lambda_function.intake.function_name }, stat = "Sum", threshold = 0 }
    # The daily report found something lost, unconfirmed or stuck.
    report-action-items = { ns = "CourtListFeed", metric = "ReportActionItems", dims = {}, stat = "Maximum", threshold = 0 }
    api-5xx             = { ns = "AWS/ApiGateway", metric = "5xx", dims = { ApiId = aws_apigatewayv2_api.this.id, Stage = "$default" }, stat = "Sum", threshold = 0 }
  }
}

resource "aws_cloudwatch_metric_alarm" "this" {
  for_each            = local.alarms
  alarm_name          = "${var.name}-${each.key}"
  namespace           = each.value.ns
  metric_name         = each.value.metric
  dimensions          = each.value.dims
  statistic           = each.value.stat
  period              = each.key == "report-action-items" ? 86400 : 60
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = each.value.threshold
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alarms.arn]
}
