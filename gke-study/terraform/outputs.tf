output "cluster_name" {
  value = google_container_cluster.lab.name
}

output "cluster_location" {
  value = google_container_cluster.lab.location
}

output "zones" {
  value = var.zones
}

output "region" {
  value = var.region
}

output "backup_bucket" {
  value = google_storage_bucket.backups.name
}

# Read by ../scripts/deploy.sh straight into a Kubernetes Secret; never printed.
output "backup_access_id" {
  value     = google_storage_hmac_key.backup.access_id
  sensitive = true
}

output "backup_secret" {
  value     = google_storage_hmac_key.backup.secret
  sensitive = true
}

output "get_credentials" {
  value = "gcloud container clusters get-credentials ${google_container_cluster.lab.name} --zone ${google_container_cluster.lab.location} --project ${var.project_id}"
}
