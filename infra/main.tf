# Root module: guards the workspace, then composes network -> aks -> platform -> app.
# Every environment applies THIS file; differences come only from envs/<env>.tfvars.

# --- Workspace guard (FR-014) ----------------------------------------------
# Applying on the 'default' workspace (or any unknown env) fails before any
# resource is planned.
resource "terraform_data" "workspace_guard" {
  lifecycle {
    precondition {
      condition     = contains(["dev", "prod", "staging"], terraform.workspace)
      error_message = "Select an environment workspace first: terraform workspace select dev|prod|staging (not '${terraform.workspace}')."
    }
  }
}

module "network" {
  source = "./modules/network"

  name_prefix = local.name_prefix
  location    = var.location
  vnet_cidr   = var.vnet_cidr
  subnet_cidr = var.subnet_cidr
  tags        = local.tags

  depends_on = [terraform_data.workspace_guard]
}

module "aks" {
  source = "./modules/aks"

  name_prefix                  = local.name_prefix
  location                     = var.location
  resource_group_name          = module.network.resource_group_name
  subnet_id                    = module.network.subnet_id
  kubernetes_version           = var.kubernetes_version
  node_vm_size                 = var.node_vm_size
  system_node_vm_size          = var.system_node_vm_size
  node_os_disk_type            = var.node_os_disk_type
  node_os_disk_size_gb         = var.node_os_disk_size_gb
  system_node_count            = var.system_node_count
  only_critical_addons_enabled = var.only_critical_addons_enabled
  user_node_min                = var.user_node_min
  user_node_max                = var.user_node_max
  enable_user_autoscale        = var.enable_user_autoscale
  api_authorized_ip_ranges     = var.api_authorized_ip_ranges
  tags                         = local.tags
}

# Let the AKS control-plane identity manage the static public IP (which lives in the
# network RG, not the AKS-managed node RG) so ingress-nginx's LB can bind it.
# This role assignment is why the CI service principal needs User Access Administrator.
resource "azurerm_role_assignment" "aks_ingress_ip" {
  scope                = module.network.resource_group_id
  role_definition_name = "Network Contributor"
  principal_id         = module.aks.cluster_identity_principal_id
}

# Media object storage (feature 035 / #97). Lives in the environment's own resource group and is
# reached over the public endpoint by the backend, so it has no dependency on the cluster.
module "storage" {
  source = "./modules/storage"

  name_prefix         = local.name_prefix
  location            = var.location
  resource_group_name = module.network.resource_group_name
  replication_type    = var.media_storage_replication_type
  container_name      = var.media_storage_container_name
  tags                = local.tags
}

module "platform" {
  source = "./modules/platform"

  ingress_nginx_chart_version = var.ingress_nginx_chart_version
  cert_manager_chart_version  = var.cert_manager_chart_version
  public_ip_address           = module.network.public_ip_address
  public_ip_resource_group    = module.network.public_ip_resource_group
  acme_email                  = var.acme_email
  cloudflare_ipv4_ranges      = var.cloudflare_proxied ? local.cloudflare_ipv4_ranges : []

  depends_on = [module.aks, azurerm_role_assignment.aks_ingress_ip]
}

module "app" {
  source = "./modules/app"

  namespace          = local.namespace
  ingress_class_name = module.platform.ingress_class_name
  ingress_namespace  = module.platform.ingress_namespace
  pod_cidr           = module.aks.pod_cidr

  # routing / TLS
  app_hostname        = var.app_hostname
  enable_www_redirect = var.enable_www_redirect
  enable_tls          = var.enable_tls
  cluster_issuer      = var.letsencrypt_issuer

  # images
  image_repo_backend  = var.image_repo_backend
  image_repo_frontend = var.image_repo_frontend
  image_tag           = var.image_tag

  # sizing
  backend_replicas         = var.backend_replicas
  frontend_replicas        = var.frontend_replicas
  enable_backend_hpa       = var.enable_backend_hpa
  backend_hpa_max_replicas = var.backend_hpa_max_replicas
  backend_hpa_cpu_target   = var.backend_hpa_cpu_target
  backend_cpu_request      = var.backend_cpu_request
  backend_memory_request   = var.backend_memory_request
  backend_memory_limit     = var.backend_memory_limit
  postgres_cpu_request     = var.postgres_cpu_request
  postgres_memory_request  = var.postgres_memory_request
  postgres_memory_limit    = var.postgres_memory_limit

  # postgres
  postgres_storage_gb    = var.postgres_storage_gb
  postgres_storage_class = var.postgres_storage_class
  postgres_user          = var.postgres_user
  postgres_db            = var.postgres_db
  postgres_password      = var.postgres_password


  # app config
  aspnetcore_environment  = var.aspnetcore_environment
  connection_string       = local.connection_string
  jwt_issuer              = var.jwt_issuer
  jwt_audience            = var.jwt_audience
  jwt_signing_key         = var.jwt_signing_key
  chat_encryption_keys    = var.chat_encryption_keys
  resend_api_key          = var.resend_api_key
  webpush_subject         = var.webpush_subject
  webpush_public_key      = var.webpush_public_key
  webpush_private_key     = var.webpush_private_key
  email_from_address      = var.email_from_address
  email_frontend_base_url = local.email_frontend_base_url
  admin_emails            = var.admin_emails

  # media object storage (feature 035) — the connection string is sensitive and flows straight
  # from the module output into the app Secret; it is never written to tfvars.
  media_storage_connection_string = module.storage.connection_string
  media_storage_container_name    = module.storage.container_name

  # analytics (feature 033)
  umami_image               = var.umami_image
  umami_image_tag           = var.umami_image_tag
  umami_replicas            = var.umami_replicas
  analytics_hostname        = var.analytics_hostname
  umami_website_id          = var.umami_website_id
  umami_db_password         = var.umami_db_password
  umami_app_secret          = var.umami_app_secret
  umami_admin_password_hash = var.umami_admin_password_hash

  # session recording (feature 038)
  umami_replay_retention_days = var.umami_replay_retention_days

  # registry pull
  ghcr_username   = var.ghcr_username
  ghcr_pull_token = var.ghcr_pull_token

  tags = local.tags

  depends_on = [module.platform]
}
