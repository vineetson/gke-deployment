output "cluster_name" {
  value = google_container_cluster.primary.name
}

output "get_credentials_command" {
  description = "Command to configure kubectl for the cluster."
  value       = "gcloud container clusters get-credentials ${google_container_cluster.primary.name} --zone ${var.zone} --project ${var.gcp_project_id}"
}

output "artifact_registry_repo" {
  description = "Docker repo path for pushing the ./app image."
  value       = "${var.region}-docker.pkg.dev/${var.gcp_project_id}/${google_artifact_registry_repository.app.repository_id}"
}

output "lb_ip_address" {
  value = module.gke_lb.lb_ip_address
}

output "url" {
  description = "Public HTTPS URL (managed cert can take 10-60 min to become ACTIVE)."
  value       = module.gke_lb.url
}
