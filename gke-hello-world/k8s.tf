# Hello-world workload

resource "kubernetes_deployment_v1" "hello" {
  metadata {
    name = "hello-world"
    labels = {
      app = "hello-world"
    }
  }

  spec {
    replicas = var.app_replicas

    selector {
      match_labels = {
        app = "hello-world"
      }
    }

    template {
      metadata {
        labels = {
          app = "hello-world"
        }
      }

      spec {
        container {
          name  = "hello-world"
          image = var.app_image

          port {
            container_port = var.container_port
          }

          readiness_probe {
            http_get {
              path = "/"
              port = var.container_port
            }
            initial_delay_seconds = 3
            period_seconds        = 5
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "64Mi"
            }
            limits = {
              cpu    = "200m"
              memory = "128Mi"
            }
          }
        }
      }
    }
  }

  depends_on = [google_container_node_pool.primary]

  lifecycle {
    # The workload workflow updates the image after Terraform creates the Deployment.
    ignore_changes = [spec[0].template[0].spec[0].container[0].image]
  }
}

# ClusterIP Service. The cloud.google.com/neg annotation makes GKE create a
# standalone zonal NEG named local.neg_name that the load balancer attaches to.

locals {
  neg_name = "${var.name}-neg"
}

resource "kubernetes_service_v1" "hello" {
  metadata {
    name = "hello-world"
    annotations = {
      "cloud.google.com/neg" = jsonencode({
        exposed_ports = {
          "80" = { name = local.neg_name }
        }
      })
    }
  }

  spec {
    type = "ClusterIP"

    selector = {
      app = "hello-world"
    }

    port {
      port        = 80
      target_port = var.container_port
    }
  }

  wait_for_load_balancer = false
}

# The NEG is created asynchronously by the GKE NEG controller after the Service
# appears; give it time before the gke-lb module looks it up.

resource "time_sleep" "wait_for_neg" {
  create_duration = "90s"

  depends_on = [kubernetes_service_v1.hello]
}
