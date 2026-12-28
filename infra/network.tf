data "google_project" "this" {}

resource "google_project_service" "apis" {
  for_each = toset([
    "billingbudgets.googleapis.com",
    "compute.googleapis.com",
    "iam.googleapis.com",
    "iap.googleapis.com",
    "monitoring.googleapis.com",
    "run.googleapis.com",
    "secretmanager.googleapis.com",
  ])
  service            = each.value
  disable_on_destroy = false
}

resource "google_compute_network" "food" {
  name                    = "food"
  auto_create_subnetworks = false
  depends_on              = [google_project_service.apis]
}

# Flow logs add log volume and cost that a single-user project does not justify.
# Cloud Run sends only private ranges into this subnet, so Google APIs are not reached through it.
#trivy:ignore:GCP-0029
#trivy:ignore:GCP-0076
#trivy:ignore:GCP-0075
resource "google_compute_subnetwork" "run" {
  name          = "food-run"
  network       = google_compute_network.food.id
  region        = var.region
  ip_cidr_range = "10.10.0.0/26"
}

# Flow logs add log volume and cost that a single-user project does not justify.
#trivy:ignore:GCP-0029
#trivy:ignore:GCP-0076
resource "google_compute_subnetwork" "db" {
  name                     = "food-db"
  network                  = google_compute_network.food.id
  region                   = var.region
  ip_cidr_range            = "10.10.1.0/28"
  private_ip_google_access = true
}

resource "google_compute_firewall" "postgres_from_run" {
  name          = "food-postgres-from-run"
  network       = google_compute_network.food.id
  source_ranges = [google_compute_subnetwork.run.ip_cidr_range]
  target_tags   = ["food-db"]
  allow {
    protocol = "tcp"
    ports    = ["5432"]
  }
}

resource "google_compute_firewall" "ssh_from_iap" {
  name          = "food-ssh-from-iap"
  network       = google_compute_network.food.id
  source_ranges = ["35.235.240.0/20"]
  target_tags   = ["food-db"]
  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}
