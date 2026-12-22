# APIs needed by the cluster, Artifact Registry, load balancer and Cloud Endpoints

locals {
  apis = [
    "compute.googleapis.com",
    "container.googleapis.com",
    "artifactregistry.googleapis.com",
    "servicemanagement.googleapis.com",
    "servicecontrol.googleapis.com",
    "serviceusage.googleapis.com",
    "endpoints.googleapis.com",
  ]
}

resource "google_project_service" "apis" {
  for_each           = toset(local.apis)
  project            = var.gcp_project_id
  service            = each.value
  disable_on_destroy = false
}
