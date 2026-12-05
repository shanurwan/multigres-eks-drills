# Budget alerts plus a hard stop, the same guard as the Counsel project uses.
#
# Emails go to the billing account's admins at 25, 50, 75 and 90% of the budget.
# At 100% the guard function unlinks billing from THIS project only, which stops
# the cluster and every other paid service in it. Budget data lags real usage by
# hours, so the real ceiling is the budget plus a few hours of spend. Destroying
# the lab at the end of every session is the actual cost control; this is the
# backstop for a forgotten cluster.

resource "google_pubsub_topic" "billing_alerts" {
  # checkov:skip=CKV_GCP_83:Cloud KMS keys are billed. Google-managed encryption at rest applies.
  name       = "billing-alerts"
  depends_on = [google_project_service.apis]
}

resource "google_billing_budget" "hard_stop" {
  billing_account = var.billing_account
  display_name    = "multigres gke lab hard stop"

  budget_filter {
    projects               = ["projects/${data.google_project.this.number}"]
    credit_types_treatment = "INCLUDE_ALL_CREDITS"
  }

  amount {
    specified_amount {
      currency_code = var.budget_currency
      units         = tostring(var.hard_stop_amount)
    }
  }

  dynamic "threshold_rules" {
    for_each = [0.25, 0.5, 0.75, 0.9, 1.0]
    content {
      threshold_percent = threshold_rules.value
      spend_basis       = "CURRENT_SPEND"
    }
  }

  all_updates_rule {
    pubsub_topic                   = google_pubsub_topic.billing_alerts.id
    schema_version                 = "1.0"
    disable_default_iam_recipients = false
  }

  depends_on = [google_project_service.apis]
}

# --- the guard function ------------------------------------------------------

resource "google_service_account" "billing_guard" {
  account_id   = "billing-guard"
  display_name = "Unlinks billing when the hard stop is reached"
  depends_on   = [google_project_service.apis]
}

# The narrowest roles that can read and unlink billing on this one project.
resource "google_project_iam_member" "billing_guard" {
  for_each = toset(["roles/billing.projectManager", "roles/browser", "roles/eventarc.eventReceiver"])
  project  = var.project_id
  role     = each.value
  member   = google_service_account.billing_guard.member
}

resource "google_service_account" "builder" {
  account_id   = "functions-builder"
  display_name = "Builds Cloud Run functions"
  depends_on   = [google_project_service.apis]
}

resource "google_project_iam_member" "builder" {
  for_each = toset([
    "roles/artifactregistry.writer",
    "roles/logging.logWriter",
    "roles/storage.objectViewer",
  ])
  project = var.project_id
  role    = each.value
  member  = google_service_account.builder.member
}

resource "google_artifact_registry_repository" "functions" {
  # checkov:skip=CKV_GCP_84:Cloud KMS keys are billed. Google-managed encryption at rest applies.
  repository_id = "functions"
  location      = var.region
  format        = "DOCKER"

  cleanup_policy_dry_run = false
  cleanup_policies {
    id     = "keep-latest-2"
    action = "KEEP"
    most_recent_versions {
      keep_count = 2
    }
  }
  depends_on = [google_project_service.apis]
}

resource "google_storage_bucket" "function_source" {
  # checkov:skip=CKV_GCP_62:Holds only the guard's build zips, deleted after 7 days.
  # checkov:skip=CKV_GCP_78:Content-addressed objects, deleted on purpose after 7 days.
  name                        = "${var.project_id}-function-source"
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = true

  lifecycle_rule {
    condition {
      age = 7
    }
    action {
      type = "Delete"
    }
  }
  depends_on = [google_project_service.apis]
}

data "archive_file" "billing_guard" {
  type        = "zip"
  source_dir  = "${path.module}/billing_guard"
  output_path = "${path.module}/.build/billing_guard.zip"
  excludes    = ["__pycache__"]
}

resource "google_storage_bucket_object" "billing_guard" {
  name   = "billing_guard-${data.archive_file.billing_guard.output_md5}.zip"
  bucket = google_storage_bucket.function_source.name
  source = data.archive_file.billing_guard.output_path
}

resource "google_cloudfunctions2_function" "billing_guard" {
  name     = "billing-guard"
  location = var.region

  build_config {
    runtime           = "python313"
    entry_point       = "on_budget"
    service_account   = google_service_account.builder.id
    docker_repository = google_artifact_registry_repository.functions.id
    source {
      storage_source {
        bucket = google_storage_bucket.function_source.name
        object = google_storage_bucket_object.billing_guard.name
      }
    }
  }

  service_config {
    max_instance_count    = 1
    available_memory      = "256M"
    timeout_seconds       = 60
    ingress_settings      = "ALLOW_INTERNAL_ONLY"
    service_account_email = google_service_account.billing_guard.email
    environment_variables = {
      PROJECT_ID       = var.project_id
      HARD_STOP_AMOUNT = tostring(var.hard_stop_amount)
      BUDGET_CURRENCY  = var.budget_currency
      DRY_RUN          = tostring(var.guard_dry_run)
    }
  }

  event_trigger {
    trigger_region        = var.region
    event_type            = "google.cloud.pubsub.topic.v1.messagePublished"
    pubsub_topic          = google_pubsub_topic.billing_alerts.id
    retry_policy          = "RETRY_POLICY_RETRY"
    service_account_email = google_service_account.billing_guard.email
  }

  depends_on = [google_project_iam_member.builder]
}

resource "google_cloud_run_service_iam_member" "billing_guard_invoker" {
  location = var.region
  service  = google_cloudfunctions2_function.billing_guard.name
  role     = "roles/run.invoker"
  member   = google_service_account.billing_guard.member
}
