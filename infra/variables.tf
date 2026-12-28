variable "project_id" { type = string }
variable "billing_account" { type = string }
variable "alert_email" { type = string }

variable "region" {
  type    = string
  default = "us-west1"
}

variable "zone" {
  type    = string
  default = "us-west1-b"
}

variable "image" {
  type        = string
  description = "openNutrition image pinned by digest (this is 0.3.3)."
  default     = "ghcr.io/duartesantos8/opennutrition@sha256:1dc9eb3f8ba040313eb82fbb226d82310aa5e8dba029e44f8262b1f62277f03c"
}

variable "app_enabled" {
  type        = bool
  description = "Create the Cloud Run service. Keep false until the database is restored and the secret has a version."
  default     = false
}

variable "app_public" {
  type        = bool
  description = "Skip the IAM check so the phone can reach the app. False blocks everyone without the invoker role."
  default     = false
}

variable "db_vm_external_ip" {
  type        = bool
  description = "Temporarily attach a paid public IPv4 address for package installs and patching."
  default     = false
}

variable "monthly_budget" {
  type        = number
  description = "Whole units of the billing account's own currency."
  default     = 8
}
