variable "gcp_project_id" {
  description = "The GCP project ID to deploy resources into."
  type        = string
}

variable "region" {
  description = "GCP region."
  type        = string
  default     = "us-central1"
}

variable "zone" {
  description = "Zone for the (zonal) GKE cluster. A single zone keeps the NEG setup simple: one zone, one NEG."
  type        = string
  default     = "us-central1-a"
}

variable "env_name" {
  description = "The environment name, e.g., dev, prod."
  type        = string
  default     = "dev"
}

variable "name" {
  description = "Name prefix for the cluster, network and load balancer resources."
  type        = string
  default     = "gke-hello"
}

variable "node_machine_type" {
  description = "Machine type for the GKE node pool."
  type        = string
  default     = "e2-medium"
}

variable "node_min_count" {
  description = "Minimum nodes in the node pool."
  type        = number
  default     = 1
}

variable "node_max_count" {
  description = "Maximum nodes in the node pool."
  type        = number
  default     = 3
}

variable "app_image" {
  description = "Container image to deploy. Defaults to Google's public hello-app sample (listens on 8080). To use the app in ./app, build and push it to the Artifact Registry repo (see README) and set this to that image."
  type        = string
  default     = "us-docker.pkg.dev/google-samples/containers/gke/hello-app:1.0"
}

variable "app_replicas" {
  description = "Number of pod replicas."
  type        = number
  default     = 2
}

variable "container_port" {
  description = "Port the container listens on."
  type        = number
  default     = 8080
}
