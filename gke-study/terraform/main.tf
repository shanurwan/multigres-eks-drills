# A 3-zone GKE cluster for the same Multigres drills as ../../terraform (EKS).
#
# Zonal control plane with nodes in three zones: GKE's free tier covers the
# management fee of one zonal cluster per billing account, a regional one is
# billed. The control plane's zone is var.zones[0]; a drill that takes that
# zone down does not take the API server with it (it runs outside the nodes),
# but note it in results.
#
# Dataplane V2 is GKE's Cilium-based datapath, so the operator's
# NetworkPolicies are enforced by Cilium.

locals {
  apis = [
    "artifactregistry.googleapis.com",
    "billingbudgets.googleapis.com",
    "cloudbilling.googleapis.com",
    "cloudbuild.googleapis.com",
    "cloudfunctions.googleapis.com",
    "cloudresourcemanager.googleapis.com",
    "compute.googleapis.com",
    "container.googleapis.com",
    "eventarc.googleapis.com",
    "iam.googleapis.com",
    "logging.googleapis.com",
    "pubsub.googleapis.com",
    "run.googleapis.com",
    "storage.googleapis.com",
  ]
  zone_suffix = { for z in var.zones : z => substr(z, length(z) - 1, 1) }
}

data "google_project" "this" {}

resource "google_project_service" "apis" {
  for_each           = toset(local.apis)
  service            = each.value
  disable_on_destroy = false
}

# --- network ------------------------------------------------------------------

resource "google_compute_network" "lab" {
  name                    = "mg-lab"
  auto_create_subnetworks = false
  depends_on              = [google_project_service.apis]
}

resource "google_compute_subnetwork" "nodes" {
  name          = "mg-nodes"
  network       = google_compute_network.lab.id
  region        = var.region
  ip_cidr_range = "10.20.0.0/20"

  secondary_ip_range {
    range_name    = "pods"
    ip_cidr_range = "10.24.0.0/14"
  }
  secondary_ip_range {
    range_name    = "services"
    ip_cidr_range = "10.28.0.0/20"
  }
}

# --- cluster ------------------------------------------------------------------

resource "google_service_account" "nodes" {
  account_id   = "mg-nodes"
  display_name = "GKE nodes (logs and metrics only)"
  depends_on   = [google_project_service.apis]
}

resource "google_project_iam_member" "nodes" {
  for_each = toset([
    "roles/logging.logWriter",
    "roles/monitoring.metricWriter",
    "roles/monitoring.viewer",
    "roles/stackdriver.resourceMetadata.writer",
  ])
  project = var.project_id
  role    = each.value
  member  = google_service_account.nodes.member
}

resource "google_container_cluster" "lab" {
  name     = "multigres-lab"
  location = var.zones[0]

  node_locations           = slice(var.zones, 1, length(var.zones))
  remove_default_node_pool = true
  initial_node_count       = 1
  deletion_protection      = false

  network           = google_compute_network.lab.id
  subnetwork        = google_compute_subnetwork.nodes.id
  datapath_provider = "ADVANCED_DATAPATH"

  ip_allocation_policy {
    cluster_secondary_range_name  = "pods"
    services_secondary_range_name = "services"
  }

  master_authorized_networks_config {
    dynamic "cidr_blocks" {
      for_each = var.admin_cidrs
      content {
        cidr_block   = cidr_blocks.value
        display_name = "admin"
      }
    }
  }

  # New GKE customers can't opt out of release channels any more. STABLE plus an
  # exclusion of minor and node upgrades keeps versions still during drills
  # (control-plane patches can still happen; note the version in each result).
  # Node replacement is a drill of its own (ng-upgrade).
  release_channel {
    channel = "STABLE"
  }

  maintenance_policy {
    recurring_window {
      start_time = "2026-12-05T16:00:00Z"
      end_time   = "2026-12-06T00:00:00Z"
      recurrence = "FREQ=WEEKLY;BYDAY=SA,SU"
    }
    maintenance_exclusion {
      exclusion_name = "drills"
      start_time     = "2026-12-05T00:00:00Z"
      end_time       = "2027-02-28T00:00:00Z"
      exclusion_options {
        scope = "NO_MINOR_OR_NODE_UPGRADES"
      }
    }
  }

  workload_identity_config {
    workload_pool = "${var.project_id}.svc.id.goog"
  }

  logging_config {
    enable_components = ["SYSTEM_COMPONENTS"]
  }
  monitoring_config {
    enable_components = ["SYSTEM_COMPONENTS"]
    managed_prometheus {
      enabled = false
    }
  }

  # The default pool is removed at once; its settings only need to be valid.
  node_config {
    machine_type    = var.machine_type
    service_account = google_service_account.nodes.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]
  }

  lifecycle {
    ignore_changes = [node_config]
  }
}

# One pool per zone, so one zone can be scaled to 0 or cut off on its own.
resource "google_container_node_pool" "zone" {
  for_each = local.zone_suffix

  name           = "z-${each.value}"
  cluster        = google_container_cluster.lab.id
  location       = var.zones[0]
  node_locations = [each.key]
  node_count     = 1

  management {
    auto_repair  = true
    auto_upgrade = true # required on a release channel; the exclusion above holds node upgrades
  }

  upgrade_settings {
    max_surge       = 1
    max_unavailable = 0
  }

  node_config {
    machine_type    = var.machine_type
    disk_type       = "pd-balanced"
    disk_size_gb    = 50
    image_type      = "COS_CONTAINERD"
    service_account = google_service_account.nodes.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]

    # mg-<zone> lets the partition drill target one zone with a firewall rule.
    tags   = ["mg-node", "mg-${each.key}"]
    labels = var.aws_zone_label ? { "topology.k8s.aws/zone-id" = each.key } : {}

    workload_metadata_config {
      mode = "GKE_METADATA"
    }
    shielded_instance_config {
      enable_secure_boot = true
    }
  }

  # ng-upgrade switches the machine type with gcloud; don't fight it.
  lifecycle {
    ignore_changes = [node_config[0].machine_type, node_count]
  }
}

# --- backups --------------------------------------------------------------------

# pgBackRest reaches GCS through its S3-compatible XML API with an HMAC key.
# The operator offers IRSA (AWS-only) or a key in a Secret; Workload Identity is
# not an option today.
resource "random_id" "bucket" {
  byte_length = 3
}

resource "google_storage_bucket" "backups" {
  # checkov:skip=CKV_GCP_62:Lab bucket, deleted with the lab.
  # checkov:skip=CKV_GCP_78:pgBackRest manages its own retention.
  name                        = "${var.project_id}-backups-${random_id.bucket.hex}"
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = true
  depends_on                  = [google_project_service.apis]
}

resource "google_service_account" "backup" {
  account_id   = "mg-backup"
  display_name = "pgBackRest (HMAC key for the S3 API)"
  depends_on   = [google_project_service.apis]
}

resource "google_storage_bucket_iam_member" "backup" {
  bucket = google_storage_bucket.backups.name
  role   = "roles/storage.objectAdmin"
  member = google_service_account.backup.member
}

resource "google_storage_hmac_key" "backup" {
  service_account_email = google_service_account.backup.email
}
