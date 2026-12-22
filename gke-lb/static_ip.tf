# External static IP address for the GKE load balancer.

resource "google_compute_global_address" "default" {
  name    = "${var.name}-static-ip"
  project = var.gcp_project_id
}
