# AKS Standard cluster: separate system + user node pools, Azure CNI Overlay,
# system-assigned managed identity, optional API-server IP allowlist.

resource "azurerm_kubernetes_cluster" "this" {
  name                = "aks-${var.name_prefix}"
  location            = var.location
  resource_group_name = var.resource_group_name
  dns_prefix          = var.name_prefix
  kubernetes_version  = var.kubernetes_version

  # System pool. Tainted CriticalAddonsOnly wherever only_critical_addons_enabled is true, so app
  # workloads land on the user pool; Dev turns it off and runs the whole cluster on this one node.
  #
  # Changing only_critical_addons_enabled CYCLES this pool — the provider lists it among the
  # default_node_pool properties that require temporary_name_for_rotation, which is set below, so
  # it is an in-place pool rotation and NOT a cluster recreate. The cycle skips cordon and drain,
  # so whatever is running on the system node at the time is disrupted.
  default_node_pool {
    name                         = "system"
    vm_size                      = var.system_node_vm_size
    os_disk_type                 = var.node_os_disk_type
    os_disk_size_gb              = var.node_os_disk_size_gb
    node_count                   = var.system_node_count
    vnet_subnet_id               = var.subnet_id
    only_critical_addons_enabled = var.only_critical_addons_enabled
    orchestrator_version         = var.kubernetes_version
    temporary_name_for_rotation  = "systmp"
  }

  # Required from azurerm 5.0. "Manual" is the classic behaviour this cluster has always
  # had: nodes come from the pools declared below. "Auto" would hand sizing to Node Auto
  # Provisioning (Karpenter), which would make default_node_pool/user pool advisory —
  # not what this architecture wants.
  node_provisioning_profile {
    mode = "Manual"
  }

  identity {
    type = "SystemAssigned"
  }

  # azurerm 5.0 flipped this default from false to true. Pinned explicitly rather than
  # inherited, so the value is a decision in the file instead of a property of whichever
  # provider version happens to be resolved.
  #
  # MUST be true: the live clusters already have the OIDC issuer ON, and this field is
  # ForceNew — setting it false to "preserve 4.x behaviour" plans as a DESTROY/RECREATE
  # of the whole cluster (verified against dev state, which cascades into the user node
  # pool and the ingress-IP role assignment). true matches live state and the 5.0
  # default, so this reads as a no-op. Also the prerequisite for the workload-identity
  # move that modules/storage/main.tf describes.
  oidc_issuer_enabled = true

  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    # A network-policy ENGINE (#253). Without one the API server accepts NetworkPolicy objects and
    # nothing enforces them — the app module's policies would apply cleanly and do nothing.
    # Cilium is AKS's recommended engine for overlay clusters; the dataplane and the policy engine
    # must both say cilium.
    #
    # Verified against Dev state before this went in: plans as an IN-PLACE update, not a
    # replacement. AKS applies it by REIMAGING every node at once, so the one apply that switches
    # an existing cluster over takes the environment down for several minutes. A new cluster gets
    # it from creation.
    network_data_plane = "cilium"
    network_policy     = "cilium"
    load_balancer_sku  = "standard"
    pod_cidr           = "10.244.0.0/16"
    service_cidr       = "10.0.0.0/16"
    dns_service_ip     = "10.0.0.10"
  }

  dynamic "api_server_access_profile" {
    for_each = length(var.api_authorized_ip_ranges) > 0 ? [1] : []
    content {
      authorized_ip_ranges = var.api_authorized_ip_ranges
    }
  }

  tags = var.tags
}

# User pool: app workloads. Autoscales only when enabled (prod); fixed on dev.
resource "azurerm_kubernetes_cluster_node_pool" "user" {
  name                  = "user"
  kubernetes_cluster_id = azurerm_kubernetes_cluster.this.id
  vm_size               = var.node_vm_size
  os_disk_type          = var.node_os_disk_type
  os_disk_size_gb       = var.node_os_disk_size_gb
  vnet_subnet_id        = var.subnet_id
  orchestrator_version  = var.kubernetes_version

  # vm_size and os_disk_type are ForceNew on a node pool. Without this name, changing either
  # DESTROYS this pool and then creates it — the cluster is left with no user nodes, and the
  # Postgres PVC is detached, for as long as the create takes. With it, AKS cycles through a
  # temporary pool instead. The system pool has carried the equivalent since it was written.
  temporary_name_for_rotation = "usertmp"

  auto_scaling_enabled = var.enable_user_autoscale
  node_count           = var.enable_user_autoscale ? null : var.user_node_min
  min_count            = var.enable_user_autoscale ? var.user_node_min : null
  max_count            = var.enable_user_autoscale ? var.user_node_max : null

  tags = var.tags
}
