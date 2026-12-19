variable "name" {
  type    = string
  default = "cath-receiver"
}

variable "region" {
  description = "Where everything runs. Court data should stay in the UK, so only London is allowed unless allow_non_uk_region is set."
  type        = string
  default     = "eu-west-2"
}

variable "allow_non_uk_region" {
  description = "Escape hatch for a synthetic-data drill in an account that cannot use London. Never for real data."
  type        = bool
  default     = false
}

variable "retention_days_after_display_to" {
  description = "How long a publication is kept after its display period ends. Set this to what the licence allows."
  type        = number
  default     = 30
}

variable "noncurrent_version_days" {
  description = "How long S3 keeps overwritten or deleted object versions (the undo window) before removing them for good."
  type        = number
  default     = 7
}

variable "alarm_email" {
  type    = string
  default = ""
}

variable "db_instance_class" {
  type    = string
  default = "db.t4g.micro"
}
