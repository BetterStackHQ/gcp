variable "project_id" {
  type        = string
  description = "GCP project ID where resources will be created"
}

variable "org_id" {
  type        = string
  default     = null
  description = "GCP organization ID. If set: org-level sink + IAM. If null: project-level only."
}

variable "source_token" {
  type        = string
  sensitive   = true
  description = "Better Stack source token"
}

variable "ingesting_host" {
  type        = string
  description = "Better Stack ingestion host (provided in your Better Stack source settings)"
}

variable "betterstack_sa_email" {
  type        = string
  default     = "gcp-integration@better-stack.iam.gserviceaccount.com"
  description = "Better Stack SA email for impersonation"
}

variable "region" {
  type        = string
  default     = "europe-west1"
  description = "Region of the Cloud Run worker pool that forwards logs"
}

variable "batch_count" {
  type        = number
  default     = 100
  description = "Log entries per request to Better Stack"
}

variable "log_filter" {
  type        = string
  default     = ""
  description = "Initial inclusion filter for the log sink (Logging query language). Empty = all logs. Managed remotely via API after setup."
}

variable "forwarder_project_id" {
  type        = string
  default     = null
  description = "Project for the Pub/Sub topic and the log forwarder. Defaults to project_id. Use one central project to forward the logs of many projects with one forwarder."
}

variable "create_forwarder" {
  type        = bool
  default     = true
  description = "Create a log forwarder for this source alone. Set to false when a separate forwarder module serves it (pass this module's forward output to it)."
}
