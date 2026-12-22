output "lb_ip_address" {
  description = "Static IP address of the load balancer."
  value       = google_compute_global_address.default.address
}

output "endpoint_hostname" {
  description = "Cloud Endpoints DNS name serving the load balancer."
  value       = local.hostname
}

output "url" {
  description = "HTTPS URL of the load balancer."
  value       = "https://${local.hostname}"
}
