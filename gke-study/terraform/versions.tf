terraform {
  required_version = ">= 1.9"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.6"
    }
  }
  # Local state (gitignored), like ../../terraform. Destroy at the end of every session.
}

provider "google" {
  project = var.project_id
  region  = var.region

  # Budget and billing calls are charged to this project's quota, not to
  # whatever project gcloud last pointed at.
  user_project_override = true
  billing_project       = var.project_id
}
