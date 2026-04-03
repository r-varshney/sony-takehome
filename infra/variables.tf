variable "aws_region" {
  description = "AWS region for all resources"
  type        = string
  default     = "us-west-2"
}

variable "environment" {
  description = "Deployment environment (prod, staging, dev)"
  type        = string
  default     = "prod"
}

variable "app_name" {
  description = "Application name for tagging and naming"
  type        = string
  default     = "data-platform"
}

variable "owner" {
  description = "Team or individual responsible for these resources"
  type        = string
  default     = "eng-data"
}

variable "cost_center" {
  description = "Cost center for billing allocation"
  type        = string
  default     = "1234"
}

variable "raw_retention_days" {
  description = "Days before raw CSVs transition to Infrequent Access"
  type        = number
  default     = 30
}

variable "raw_expire_days" {
  description = "Days before raw objects are deleted entirely"
  type        = number
  default     = 90
}

variable "monthly_budget_usd" {
  description = "Monthly AWS spend threshold that triggers a budget alert (USD)"
  type        = number
  default     = 2000
}

variable "budget_alert_email" {
  description = "Email address to receive AWS Budget alert notifications"
  type        = string
  default     = "eng-data@company.com"
}

variable "databricks_account_id" {
  description = "Databricks account ID (used for trust policy)"
  type        = string
  default     = "databricks-account-placeholder"
}
