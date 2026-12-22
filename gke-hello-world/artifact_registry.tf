# Docker repo for building/pushing the hello-world app in ./app (optional;
# the default app_image uses Google's public sample instead).

resource "google_artifact_registry_repository" "app" {
  project       = var.gcp_project_id
  location      = var.region
  repository_id = "${var.name}-repo"
  format        = "DOCKER"

  depends_on = [google_project_service.apis]
}
