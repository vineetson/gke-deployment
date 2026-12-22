# Cloud Endpoints service: gives the static IP a free DNS name
# (<name>-<env>.endpoints.<project>.cloud.goog) so a Google-managed SSL
# certificate can be issued without owning a domain.

locals {
  hostname = "${var.name}-${var.env_name}.endpoints.${var.gcp_project_id}.cloud.goog"
}

resource "google_endpoints_service" "default" {
  service_name = local.hostname
  project      = var.gcp_project_id
  openapi_config = templatefile(
    "${path.module}/openapi.yaml.tpl",
    {
      hostname  = local.hostname
      static_ip = google_compute_global_address.default.address
    }
  )
}
