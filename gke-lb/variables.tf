variable "gcp_project_id" {
  description = "The GCP project ID to deploy resources into."
  type        = string
}

variable "env_name" {
  description = "The environment name, e.g., dev, prod."
  type        = string
  default     = "dev"
}

variable "name" {
  description = "Name prefix for all resources and the Cloud Endpoints hostname (e.g. \"gke-app\" -> gke-app-<env>.endpoints.<project>.cloud.goog)."
  type        = string
}

variable "neg_name" {
  description = "Name of the standalone zonal NEG(s) created by GKE via the Service annotation cloud.google.com/neg: '{\"exposed_ports\": {\"80\": {\"name\": \"<neg_name>\"}}}'."
  type        = string
}

variable "neg_zones" {
  description = "Zones in which the GKE cluster has nodes/pods, i.e. where the NEG exists (one NEG per zone)."
  type        = list(string)
}

variable "backend_protocol" {
  description = "Protocol used between the load balancer and the GKE pods: HTTP, HTTPS or HTTP2."
  type        = string
  default     = "HTTP"
}

variable "backend_port_name" {
  description = "Port name for the backend service."
  type        = string
  default     = "http"
}

variable "max_rate_per_endpoint" {
  description = "Max requests per second per NEG endpoint (RATE balancing mode)."
  type        = number
  default     = 100
}

variable "health_check_path" {
  description = "HTTP request path used by the health check."
  type        = string
  default     = "/"
}

variable "health_check_port" {
  description = "Pod port used by the health check (the container/target port, since NEG endpoints are pod IPs)."
  type        = number
  default     = 80
}

variable "create_health_check_firewall" {
  description = "Create a firewall rule allowing Google health check/LB ranges to reach the pods."
  type        = bool
  default     = false
}

variable "network" {
  description = "VPC network of the GKE cluster. Required when create_health_check_firewall is true."
  type        = string
  default     = null
}

variable "node_tags" {
  description = "Network tags of the GKE nodes the firewall rule applies to. Required when create_health_check_firewall is true."
  type        = list(string)
  default     = []
}
