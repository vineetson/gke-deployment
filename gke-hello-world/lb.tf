# HTTPS load balancer + Cloud Endpoints DNS name in front of the GKE Service

module "gke_lb" {
  source = "../gke-lb"

  gcp_project_id = var.gcp_project_id
  env_name       = var.env_name
  name           = var.name

  neg_name  = local.neg_name
  neg_zones = [var.zone]

  # NEG endpoints are pod IPs, so health check the container port
  health_check_port = var.container_port
  health_check_path = "/"

  create_health_check_firewall = true
  network                      = google_compute_network.vpc.name
  node_tags                    = [local.node_tag]

  depends_on = [
    time_sleep.wait_for_neg,
    google_project_service.apis,
  ]
}
