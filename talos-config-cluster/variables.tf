variable "cluster_name" {
    type = string
}

variable "talos_version" {
    type = string
}

variable "talos_vip" {
    type = string
}

variable "talos_network_gateway" { 
    type = string
}

variable "talos_install_image" {
    type = string
}


variable "controlplane_ips" {
  type = map(string)
  description = "Map of control plane IP addresses, keyed by node number (e.g., { \"01\" = \"192.168.100.92\", \"02\" = \"192.168.100.61\" })"
}

variable "worker_ips" {
  type = map(string)
  description = "Map of worker IP addresses, keyed by node number (e.g., { \"03\" = \"192.168.100.8\", \"04\" = \"192.168.100.239\" })"
}

variable "worker_extra_disk_keys" {
  type        = list(string)
  default     = []
  description = "Worker node keys (matching worker_ips) that have an extra non-system virtio disk to provision as a Longhorn disk mounted at /var/lib/longhorn/extra"
}


variable "tailscale_authkey" {
  type        = string
  sensitive   = true
  default     = ""
  description = "Tailscale auth key (reusable, tagged) for the workers' tailscale system extension. Empty: the extension is left unconfigured. Set it in config.auto.tfvars (git-ignored)."
}

variable "harbor_tailnet_ip" {
  type        = string
  default     = "100.65.54.11"
  description = "Tailnet IP of the Harbor ingress proxy. Workers resolve harbor.drongo-bangus.ts.net to it via /etc/hosts, because Talos's resolver doesn't use MagicDNS."
}
