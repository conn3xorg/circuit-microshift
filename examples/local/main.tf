variable "port" {
  type    = number
  default = 2222
}

# up.sh boots a dated image whose kernel is older than the one Rocky's
# repositories now carry modules for, so the VM needs a reboot into it.
variable "reboot_for_kernel" {
  type    = bool
  default = true
}

module "microshift" {
  source = "../.."

  hosts                = { node = { address = "127.0.0.1", port = var.port } }
  ssh_private_key_file = "./id_ed25519"
  ssh_known_hosts_file = "./known_hosts"
  reboot_for_kernel    = var.reboot_for_kernel
}

output "kubeconfig_path" {
  value = module.microshift.kubeconfig_path
}
