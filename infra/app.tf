locals {
  service_name = "food"
  app_host     = "${local.service_name}-${data.google_project.this.number}.${var.region}.run.app"
  app_url      = "https://${local.app_host}"
}

resource "google_service_account" "app" {
  account_id   = "food-app"
  display_name = "Food app on Cloud Run"
  depends_on   = [google_project_service.apis]
}

resource "google_secret_manager_secret" "database_url" {
  secret_id = "food-database-url"
  replication {
    user_managed {
      replicas {
        location = var.region
      }
    }
  }
  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_iam_member" "app_reads_database_url" {
  secret_id = google_secret_manager_secret.database_url.id
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.app.member
}

resource "google_cloud_run_v2_service" "app" {
  count                = var.app_enabled ? 1 : 0
  name                 = local.service_name
  location             = var.region
  ingress              = "INGRESS_TRAFFIC_ALL"
  invoker_iam_disabled = var.app_public
  deletion_protection  = false

  template {
    service_account                  = google_service_account.app.email
    timeout                          = "60s"
    max_instance_request_concurrency = 40

    scaling {
      min_instance_count = 0
      max_instance_count = 1
    }

    vpc_access {
      egress = "PRIVATE_RANGES_ONLY"
      network_interfaces {
        network    = google_compute_network.food.id
        subnetwork = google_compute_subnetwork.run.id
      }
    }

    containers {
      image = var.image
      ports {
        container_port = 3000
      }

      resources {
        limits = {
          cpu    = "1"
          memory = "512Mi"
        }
        cpu_idle          = true
        startup_cpu_boost = true
      }

      startup_probe {
        period_seconds    = 2
        timeout_seconds   = 2
        failure_threshold = 90
        http_get {
          path = "/api/v1/health"
          port = 3000
        }
      }

      dynamic "env" {
        for_each = {
          APP_URL           = local.app_url
          AUTO_MIGRATE      = "true"
          AI_PROVIDER       = "none"
          COOKIE_SECURE     = "true"
          DATABASE_POOL_MAX = "5"
          DSLD_ENABLED      = "false"
          LOGIN_REQUIRED    = "true"
          OFF_USER_AGENT    = "openNutrition/0.3.3 (self-hosted)"
          REGISTRATION_OPEN = "false"
          REMINDERS         = "off"
          TRUST_PROXY       = "false"
          UPLOAD_DIR        = "/tmp/uploads"
        }
        content {
          name  = env.key
          value = env.value
        }
      }

      env {
        name = "DATABASE_URL"
        value_source {
          secret_key_ref {
            secret  = google_secret_manager_secret.database_url.secret_id
            version = "latest"
          }
        }
      }
    }
  }

  depends_on = [google_secret_manager_secret_iam_member.app_reads_database_url]
}

output "app_url" {
  value = local.app_url
}
