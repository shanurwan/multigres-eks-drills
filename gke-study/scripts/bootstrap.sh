#!/usr/bin/env bash
# Create the lab's own GCP project and link it to a billing account. Run once.
#   gke-study/scripts/bootstrap.sh XXXXXX-XXXXXX-XXXXXX
#
# A separate project keeps the lab's budget and hard stop away from anything
# else on the billing account: the guard unlinks billing from this project only.
set -euo pipefail
billing="${1:?usage: bootstrap.sh <billing-account-id>}"
project="${PROJECT_ID:-mg-gke-lab-$(openssl rand -hex 2)}"

gcloud projects create "$project" --name="multigres gke lab"
gcloud billing projects link "$project" --billing-account="$billing"
# Terraform needs these before it can enable the rest itself.
gcloud services enable serviceusage.googleapis.com cloudresourcemanager.googleapis.com \
  billingbudgets.googleapis.com cloudbilling.googleapis.com --project "$project"
echo
echo "project_id = \"$project\"   <- put this in gke-study/terraform/terraform.tfvars"
