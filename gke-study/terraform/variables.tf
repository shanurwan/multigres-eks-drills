variable "project_id" {
  type        = string
  description = "A project used only for this lab (created by ../scripts/bootstrap.sh). Never a project that runs anything else: the hard stop unlinks its billing."
}

variable "billing_account" {
  type        = string
  description = "Billing account ID, XXXXXX-XXXXXX-XXXXXX."
}

variable "region" {
  type    = string
  default = "asia-southeast1"
}

variable "zones" {
  type        = list(string)
  description = "Three zones, one node pool and one Multigres cell each."
  default     = ["asia-southeast1-a", "asia-southeast1-b", "asia-southeast1-c"]
}

variable "admin_cidrs" {
  type        = list(string)
  description = "Addresses allowed to reach the Kubernetes API, e.g. [\"203.0.113.7/32\"]."
}

variable "machine_type" {
  type        = string
  description = "One node per zone. e2-standard-2 = 2 vCPU / 8 GiB, the same shape as the EKS runs (m7i-flex.large)."
  default     = "e2-standard-2"
}

variable "aws_zone_label" {
  type        = bool
  description = <<-EOT
    Also label each node topology.k8s.aws/zone-id=<zone>. The operator pins cells
    with zoneId to that AWS-only label, so without it no cell can be scheduled by zone.
    Start with false to record what happens, then apply with true (REPORT.md, F1).
  EOT
  default     = false
}

variable "budget_currency" {
  type        = string
  default     = "MYR"
  description = "Must match the billing account's currency."
}

variable "hard_stop_amount" {
  type        = number
  default     = 400
  description = "Actual project cost (budget currency) at which billing is unlinked. RM 400 is about USD 100 at RM 4 to the dollar."
}

variable "guard_dry_run" {
  type        = bool
  default     = false
  description = "Log instead of unlinking billing. Only for testing the stop path."
}
