terraform {
  backend "gcs" {
    prefix = "gke-hello-world/state"
  }
}