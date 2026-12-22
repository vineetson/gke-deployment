# GKE backends: standalone zonal NEGs created by GKE from a Service annotation:
#
#   metadata:
#     annotations:
#       cloud.google.com/neg: '{"exposed_ports": {"80": {"name": "<neg_name>"}}}'
#
# The Service must be deployed before `terraform apply`, otherwise the NEG
# data source below cannot find the NEGs.

data "google_compute_network_endpoint_group" "gke" {
  for_each = toset(var.neg_zones)
  project  = var.gcp_project_id
  name     = var.neg_name
  zone     = each.value
}

# Health check (NEG endpoints are pod IPs, so use the container port)

resource "google_compute_health_check" "default" {
  project = var.gcp_project_id
  name    = "${var.name}-health-check"

  http_health_check {
    port         = var.health_check_port
    request_path = var.health_check_path
  }
}

# Allow Google health checkers / load balancer proxies to reach the pods

resource "google_compute_firewall" "health_check" {
  count   = var.create_health_check_firewall ? 1 : 0
  project = var.gcp_project_id
  name    = "${var.name}-allow-lb-health-check"
  network = var.network

  direction     = "INGRESS"
  source_ranges = ["130.211.0.0/22", "35.191.0.0/16"]
  target_tags   = var.node_tags

  allow {
    protocol = "tcp"
    ports    = [tostring(var.health_check_port)]
  }
}

# Managed SSL certificate for the Cloud Endpoints hostname

resource "google_compute_managed_ssl_certificate" "default" {
  project = var.gcp_project_id
  name    = "${var.name}-${var.gcp_project_id}-ssl-cert"
  managed {
    domains = [local.hostname]
  }
  depends_on = [google_endpoints_service.default]
}

# Backend service: one backend per zonal NEG

resource "google_compute_backend_service" "default" {
  project       = var.gcp_project_id
  name          = "${var.name}-lb-backend"
  protocol      = var.backend_protocol
  port_name     = var.backend_port_name
  health_checks = [google_compute_health_check.default.id]

  dynamic "backend" {
    for_each = data.google_compute_network_endpoint_group.gke
    content {
      group                 = backend.value.id
      balancing_mode        = "RATE"
      max_rate_per_endpoint = var.max_rate_per_endpoint
    }
  }
}

# URL map

resource "google_compute_url_map" "default" {
  project         = var.gcp_project_id
  name            = "${var.name}-lb-${var.env_name}"
  default_service = google_compute_backend_service.default.id
}

# Target HTTPS proxy

resource "google_compute_target_https_proxy" "default" {
  project          = var.gcp_project_id
  name             = "${var.name}-https-proxy"
  url_map          = google_compute_url_map.default.id
  ssl_certificates = [google_compute_managed_ssl_certificate.default.id]
}

# Forwarding rule

resource "google_compute_global_forwarding_rule" "default" {
  project    = var.gcp_project_id
  name       = "${var.name}-forwarding-rule"
  target     = google_compute_target_https_proxy.default.id
  port_range = "443"
  ip_address = google_compute_global_address.default.address
}
