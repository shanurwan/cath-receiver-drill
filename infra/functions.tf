# Package: receiver/*.py + pg8000 + the RDS CA bundle, built by infra/build.sh into .build/fn
data "archive_file" "fn" {
  type        = "zip"
  source_dir  = "${path.module}/.build/fn"
  output_path = "${path.module}/.build/fn.zip"
}

locals {
  db_env = {
    DB_HOST                 = aws_db_instance.this.address
    DB_PORT                 = "5432"
    DB_NAME                 = "feed"
    DB_IAM_AUTH             = "1"
    DB_CA_FILE              = "/var/task/global-bundle.pem"
    DB_TIMEOUT              = "5"
    DB_STATEMENT_TIMEOUT_MS = "5000"
  }
  vpc = {
    subnet_ids         = aws_subnet.private[*].id
    security_group_ids = [aws_security_group.fn.id]
  }
  rds_connect = "arn:aws:rds-db:${var.region}:${data.aws_caller_identity.this.account_id}:dbuser:${aws_db_instance.this.resource_id}"
}

data "aws_iam_policy_document" "lambda_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

# ---------- intake: store the request, queue it, answer. No database, no VPC. ----------
resource "aws_iam_role" "intake" {
  name               = "${var.name}-intake"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

resource "aws_iam_role_policy" "intake" {
  role = aws_iam_role.intake.id
  policy = jsonencode({
    Statement = [
      { Effect = "Allow", Action = "s3:PutObject", Resource = "${aws_s3_bucket.raw.arn}/raw/*" },
      { Effect = "Allow", Action = ["kms:GenerateDataKey", "kms:Encrypt"], Resource = aws_kms_key.data.arn },
      { Effect = "Allow", Action = "sqs:SendMessage", Resource = aws_sqs_queue.intake.arn },
      { Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"], Resource = "${aws_cloudwatch_log_group.fn["intake"].arn}:*" },
    ]
  })
}

resource "aws_lambda_function" "intake" {
  function_name    = "${var.name}-intake"
  role             = aws_iam_role.intake.arn
  runtime          = "python3.12"
  architectures    = ["arm64"]
  handler          = "intake.handler"
  filename         = data.archive_file.fn.output_path
  source_code_hash = data.archive_file.fn.output_base64sha256
  memory_size      = 256
  timeout          = 10
  environment {
    variables = { RAW_BUCKET = aws_s3_bucket.raw.id, QUEUE_URL = aws_sqs_queue.intake.url }
  }
  depends_on = [aws_cloudwatch_log_group.fn]
}

# ---------- worker: apply queued requests to the database ----------
resource "aws_iam_role" "worker" {
  name               = "${var.name}-worker"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

resource "aws_iam_role_policy_attachment" "worker_vpc" {
  role       = aws_iam_role.worker.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy" "worker" {
  role = aws_iam_role.worker.id
  policy = jsonencode({
    Statement = [
      { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:DeleteObjectVersion", "s3:GetObjectVersion"], Resource = "${aws_s3_bucket.raw.arn}/*" },
      { Effect = "Allow", Action = ["s3:ListBucket", "s3:ListBucketVersions"], Resource = aws_s3_bucket.raw.arn },
      { Effect = "Allow", Action = ["kms:Decrypt", "kms:GenerateDataKey", "kms:Encrypt"], Resource = aws_kms_key.data.arn },
      { Effect = "Allow", Action = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:GetQueueAttributes"], Resource = aws_sqs_queue.intake.arn },
      { Effect = "Allow", Action = "rds-db:connect", Resource = "${local.rds_connect}/feed_worker" },
    ]
  })
}

resource "aws_lambda_function" "worker" {
  function_name    = "${var.name}-worker"
  role             = aws_iam_role.worker.arn
  runtime          = "python3.12"
  architectures    = ["arm64"]
  handler          = "worker.handler"
  filename         = data.archive_file.fn.output_path
  source_code_hash = data.archive_file.fn.output_base64sha256
  memory_size      = 256
  timeout          = 20
  environment {
    variables = merge(local.db_env, { DB_USER = "feed_worker", RAW_BUCKET = aws_s3_bucket.raw.id })
  }
  vpc_config {
    subnet_ids         = local.vpc.subnet_ids
    security_group_ids = local.vpc.security_group_ids
  }
  depends_on = [aws_cloudwatch_log_group.fn, aws_iam_role_policy_attachment.worker_vpc]
}

resource "aws_lambda_event_source_mapping" "worker" {
  event_source_arn        = aws_sqs_queue.intake.arn
  function_name           = aws_lambda_function.worker.arn
  batch_size              = 10
  function_response_types = ["ReportBatchItemFailures"]
  scaling_config { maximum_concurrency = 5 } # keeps database connections bounded
}

# ---------- ops: same code and role as the worker, for operator actions; not on the API ----------
resource "aws_lambda_function" "ops" {
  function_name    = "${var.name}-ops"
  role             = aws_iam_role.worker.arn
  runtime          = "python3.12"
  architectures    = ["arm64"]
  handler          = "worker.admin_handler"
  filename         = data.archive_file.fn.output_path
  source_code_hash = data.archive_file.fn.output_base64sha256
  memory_size      = 256
  timeout          = 300
  environment {
    variables = merge(local.db_env, { DB_USER = "feed_worker", RAW_BUCKET = aws_s3_bucket.raw.id,
    RETENTION_DAYS_AFTER_DISPLAY_TO = tostring(var.retention_days_after_display_to) })
  }
  vpc_config {
    subnet_ids         = local.vpc.subnet_ids
    security_group_ids = local.vpc.security_group_ids
  }
  depends_on = [aws_cloudwatch_log_group.fn, aws_iam_role_policy_attachment.worker_vpc]
}

# Expire publications daily: HMCTS sends no notice when a publication's display period ends.
resource "aws_cloudwatch_event_rule" "sweep" {
  name                = "${var.name}-retention-sweep"
  schedule_expression = "cron(30 2 * * ? *)"
}

resource "aws_cloudwatch_event_target" "sweep" {
  rule  = aws_cloudwatch_event_rule.sweep.name
  arn   = aws_lambda_function.ops.arn
  input = jsonencode({ action = "sweep" })
}

resource "aws_lambda_permission" "sweep" {
  statement_id  = "sweep"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.ops.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.sweep.arn
}

# ---------- replay: re-queue stored requests after a restore. S3 and SQS only, so outside the private network ----------
resource "aws_iam_role" "replay" {
  name               = "${var.name}-replay"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

resource "aws_iam_role_policy" "replay" {
  role = aws_iam_role.replay.id
  policy = jsonencode({
    Statement = [
      { Effect = "Allow", Action = "s3:ListBucket", Resource = aws_s3_bucket.raw.arn },
      { Effect = "Allow", Action = "sqs:SendMessage", Resource = aws_sqs_queue.intake.arn },
      { Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"], Resource = "${aws_cloudwatch_log_group.fn["replay"].arn}:*" },
    ]
  })
}

resource "aws_lambda_function" "replay" {
  function_name    = "${var.name}-replay"
  role             = aws_iam_role.replay.arn
  runtime          = "python3.12"
  architectures    = ["arm64"]
  handler          = "worker.replay"
  filename         = data.archive_file.fn.output_path
  source_code_hash = data.archive_file.fn.output_base64sha256
  memory_size      = 256
  timeout          = 300
  environment {
    variables = { RAW_BUCKET = aws_s3_bucket.raw.id, QUEUE_URL = aws_sqs_queue.intake.url }
  }
  depends_on = [aws_cloudwatch_log_group.fn]
}

# ---------- report: daily completeness report. Reads the API access log, asks the ops function for the ledger ----------
resource "aws_iam_role" "report" {
  name               = "${var.name}-report"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

resource "aws_iam_role_policy" "report" {
  role = aws_iam_role.report.id
  policy = jsonencode({
    Statement = [
      { Effect = "Allow", Action = "logs:StartQuery", Resource = "${aws_cloudwatch_log_group.api.arn}:*" },
      { Effect = "Allow", Action = "logs:DescribeLogGroups", Resource = "arn:aws:logs:${var.region}:${data.aws_caller_identity.this.account_id}:log-group:*" },
      { Effect = "Allow", Action = "logs:GetQueryResults", Resource = "*" }, # takes a query id, no resource scoping
      { Effect = "Allow", Action = "lambda:InvokeFunction", Resource = aws_lambda_function.ops.arn },
      { Effect = "Allow", Action = "sqs:GetQueueAttributes", Resource = [aws_sqs_queue.intake.arn, aws_sqs_queue.dlq.arn] },
      { Effect = "Allow", Action = "s3:PutObject", Resource = "${aws_s3_bucket.raw.arn}/reports/*" },
      { Effect = "Allow", Action = ["kms:GenerateDataKey", "kms:Encrypt"], Resource = aws_kms_key.data.arn },
      { Effect = "Allow", Action = "cloudwatch:PutMetricData", Resource = "*", Condition = { StringEquals = { "cloudwatch:namespace" = "CourtListFeed" } } },
      { Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"], Resource = "${aws_cloudwatch_log_group.fn["report"].arn}:*" },
    ]
  })
}

resource "aws_lambda_function" "report" {
  function_name    = "${var.name}-report"
  role             = aws_iam_role.report.arn
  runtime          = "python3.12"
  architectures    = ["arm64"]
  handler          = "report.handler"
  filename         = data.archive_file.fn.output_path
  source_code_hash = data.archive_file.fn.output_base64sha256
  memory_size      = 512
  timeout          = 900
  environment {
    variables = { API_LOG_GROUP = aws_cloudwatch_log_group.api.name, OPS_FUNCTION = aws_lambda_function.ops.function_name,
    QUEUE_URL = aws_sqs_queue.intake.url, DLQ_URL = aws_sqs_queue.dlq.url, RAW_BUCKET = aws_s3_bucket.raw.id }
  }
  depends_on = [aws_cloudwatch_log_group.fn]
}

# After midnight UTC, for the day before (access logs can arrive a few minutes late).
resource "aws_cloudwatch_event_rule" "report" {
  name                = "${var.name}-daily-report"
  schedule_expression = "cron(15 1 * * ? *)"
}

resource "aws_cloudwatch_event_target" "report" {
  rule  = aws_cloudwatch_event_rule.report.name
  arn   = aws_lambda_function.report.arn
  input = jsonencode({})
}

resource "aws_lambda_permission" "report" {
  statement_id  = "report"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.report.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.report.arn
}

# ---------- in-app: the comparison receiver, writes to the database inside the request ----------
resource "aws_iam_role" "inapp" {
  name               = "${var.name}-inapp"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

resource "aws_iam_role_policy_attachment" "inapp_vpc" {
  role       = aws_iam_role.inapp.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy" "inapp" {
  role = aws_iam_role.inapp.id
  policy = jsonencode({
    Statement = [{ Effect = "Allow", Action = "rds-db:connect", Resource = "${local.rds_connect}/feed_inapp" }]
  })
}

resource "aws_lambda_function" "inapp" {
  function_name    = "${var.name}-inapp"
  role             = aws_iam_role.inapp.arn
  runtime          = "python3.12"
  architectures    = ["arm64"]
  handler          = "inapp.handler"
  filename         = data.archive_file.fn.output_path
  source_code_hash = data.archive_file.fn.output_base64sha256
  memory_size      = 256
  timeout          = 10
  environment {
    variables = merge(local.db_env, { DB_USER = "feed_inapp" })
  }
  vpc_config {
    subnet_ids         = local.vpc.subnet_ids
    security_group_ids = local.vpc.security_group_ids
  }
  depends_on = [aws_cloudwatch_log_group.fn, aws_iam_role_policy_attachment.inapp_vpc]
}

resource "aws_cloudwatch_log_group" "fn" {
  for_each          = toset(["intake", "worker", "ops", "inapp", "replay", "report"])
  name              = "/aws/lambda/${var.name}-${each.key}"
  retention_in_days = 14
  kms_key_id        = null
}
