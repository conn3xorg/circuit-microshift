# Facts confirm each host can run this build before anything is installed.
data "conn3x_host" "facts" {
  for_each = var.hosts

  ssh {
    host             = try(each.value.address, each.value)
    host_key         = try(each.value.host_key, null)
    user             = try(each.value.user, var.ssh_user)
    port             = try(each.value.port, var.ssh_port)
    private_key_file = try(each.value.private_key_file, var.ssh_private_key_file)
    jump_hosts       = try(each.value.jump_hosts, null)
    known_hosts_file = var.ssh_known_hosts_file
  }

  lifecycle {
    postcondition {
      condition     = contains(["rocky", "almalinux", "rhel"], self.os_id) && split(".", self.os_version)[0] == "10" && self.arch == "x86_64"
      error_message = "MicroShift from this circuit runs on x86_64 Rocky Linux 10, AlmaLinux 10 or RHEL 10."
    }
  }
}

locals {
  dir = "/var/lib/conn3x-microshift"
  # Keyed by checksum, so a changed release unpacks to a fresh directory.
  rpm_dir    = "${local.dir}/rpms-${substr(var.release.sha256, 0, 12)}"
  kubeconfig = "/var/lib/microshift/resources/kubeadmin/kubeconfig"
  packages   = sha256(jsonencode([var.release, var.dependency_rpms]))
  # A file in dependency_rpms stands in for the repository's build.
  openshift_packages = [for p in ["cri-o", "cri-tools", "openshift-clients", "runc"] : p if !contains(keys(var.dependency_rpms), p)]

  # The newest kernel installed, and the newest kernel-modules-extra the
  # repositories offer, as uname -r prints a version.
  newest_kernel = "$(rpm -q --qf '%%{VERSION}-%%{RELEASE}.%%{ARCH}\\n' kernel-core | sort -V | tail -n1)"
  newest_extra  = "$(dnf -q repoquery --latest-limit=1 --arch=\"$(uname -m)\" --qf '%%{version}-%%{release}.%%{arch}\\n' kernel-modules-extra)"

  fw_rules = "--zone=trusted --query-source=10.42.0.0/16 && firewall-cmd %s --zone=trusted --query-source=169.254.169.1 && firewall-cmd %s --zone=public --query-port=6443/tcp"
  fw_check = "firewall-cmd ${format(local.fw_rules, "", "")} && firewall-cmd --permanent ${format(local.fw_rules, "--permanent", "--permanent")}"
}

circuit "microshift" {
  hosts = var.hosts

  ssh {
    user             = var.ssh_user
    port             = var.ssh_port
    private_key_file = var.ssh_private_key_file
    known_hosts_file = var.ssh_known_hosts_file
    become           = var.ssh_become
  }

  # MicroShift puts the host's name in its certificates and won't start
  # when it's localhost, which is what some cloud images boot as when
  # nothing sets one. node.hostnameOverride doesn't get around it. This says
  # so before anything is installed.
  step "hostname" {
    command {
      command = "echo \"This host is named $(hostname), and MicroShift won't start with localhost as its node name. Give the host a name, with hostnamectl or a hostname step in a circuit that runs first.\" >&2; exit 1"
      unless  = "[ \"$(hostname -s)\" != localhost ]"
    }
  }

  # Cloud images often ship only kernel-modules-core. kube-proxy needs
  # xt_conntrack and xt_comment, which are in kernel-modules-extra. The
  # repositories carry it only for the newest kernel, so on a host that
  # hasn't booted that kernel yet this installs it with the newest kernel.
  step "kernel_modules" {
    command {
      command = "dnf -y install \"kernel-modules-extra-$(uname -r)\" || dnf -y install \"kernel-modules-extra-${local.newest_extra}\""
      unless  = "rpm -q \"kernel-modules-extra-$(uname -r)\" || rpm -q \"kernel-modules-extra-${local.newest_kernel}\""
    }
  }

  # The modules load only in the kernel they were built for. Prints the
  # newest kernel, so a newer one reboots again.
  probe "kernel" {
    command = "echo \"${local.newest_kernel}\"; rpm -q \"kernel-modules-extra-$(uname -r)\" >/dev/null"
  }

  step "kernel_reboot" {
    when    = var.reboot_for_kernel
    only_if = data.conn3x_command.microshift__kernel[each.key].exit_code != 0
    reboot {
      triggers = { kernel = trimspace(data.conn3x_command.microshift__kernel[each.key].stdout) }
      timeout  = "15m"
    }
  }

  # Without reboot_for_kernel, or if the host came back on another kernel,
  # stop here rather than reboot someone's host unasked.
  step "kernel_running" {
    command {
      command = "echo \"This host runs kernel $(uname -r), and the modules MicroShift needs are installed for ${local.newest_kernel}. Reboot into ${local.newest_kernel}, then apply again, or set reboot_for_kernel = true to have the circuit reboot it.\" >&2; exit 1"
      unless  = "rpm -q \"kernel-modules-extra-$(uname -r)\""
    }
  }

  step "conntrack_on_boot" {
    file {
      path    = "/etc/modules-load.d/microshift.conf"
      content = "nf_conntrack\n"
    }
  }

  step "conntrack" {
    command {
      command = "modprobe nf_conntrack"
      unless  = "test -e /proc/sys/net/netfilter/nf_conntrack_max"
    }
  }

  step "inotify" {
    for_each = { "fs.inotify.max_user_watches" = "524288", "fs.inotify.max_user_instances" = "16384" }
    sysctl {
      name  = item.key
      value = item.value
    }
  }

  step "dirs" {
    for_each = toset([local.rpm_dir, "${local.dir}/deps"])
    directory {
      path = item.value
    }
  }

  step "release" {
    download {
      url    = "https://github.com/microshift-io/microshift/releases/download/${var.release.tag}/microshift-rpms-x86_64.tgz"
      dest   = "${local.rpm_dir}.tgz"
      sha256 = var.release.sha256
    }
  }

  step "release_rpms" {
    archive {
      src     = "${local.rpm_dir}.tgz"
      dest    = local.rpm_dir
      creates = "${local.rpm_dir}/repodata/repomd.xml"
    }
  }

  # cri-o, cri-tools, runc and oc built for OpenShift 4.20. The mirror keeps
  # only the newest build of each, so a pinned file URL soon answers 404.
  # As a repository, dnf takes whichever 4.20 build is there and checks it
  # against Red Hat's release key.
  step "openshift_repo" {
    repository {
      name = "openshift-4.20-dependencies"
      url  = "https://mirror.openshift.com/pub/openshift-v4/x86_64/dependencies/rpms/4.20-el9-beta"
      key  = file("${path.module}/files/RPM-GPG-KEY-redhat-release.asc")
    }
  }

  step "deps" {
    for_each = var.dependency_rpms
    download {
      url    = item.value.url
      dest   = "${local.dir}/deps/${item.key}.rpm"
      sha256 = item.value.sha256
    }
  }

  # The release tarball and the RPMs in dependency_rpms are unsigned, so
  # their checksums above are what vouches for them. Runs again when either
  # changes; dnf leaves packages that are already installed alone. One
  # transaction, because cri-o needs containernetworking-plugins, which
  # only the downloaded file provides.
  step "packages" {
    command {
      command  = "dnf -y install --setopt=install_weak_deps=False --repofrompath=microshift-local,file://${local.rpm_dir} --setopt=microshift-local.gpgcheck=0 ${join(" ", [for k in keys(var.dependency_rpms) : "${local.dir}/deps/${k}.rpm"])} ${join(" ", local.openshift_packages)} microshift-${var.release.tag} microshift-kindnet-${var.release.tag}"
      triggers = { packages = local.packages }
    }
  }

  # cri-o's storage library needs runroot and graphroot set, and Rocky
  # Linux 10's /usr/share/containers/storage.conf leaves them to newer
  # defaults, so cri-o exits with "runroot must be set". cri-o gets a file
  # of its own with podman's root defaults, which leaves podman alone.
  step "crio_storage" {
    file {
      path    = "/etc/crio/storage.conf"
      content = <<-EOT
        [storage]
        driver = "overlay"
        runroot = "/run/containers/storage"
        graphroot = "/var/lib/containers/storage"

        [storage.options.overlay]
        mountopt = "nodev"
      EOT
    }
  }

  # The same release moved policy.json to /usr/share/containers, where
  # this cri-o doesn't look, so every pod sandbox failed to start.
  step "crio_conf_dir" {
    directory {
      path = "/etc/crio/crio.conf.d"
    }
  }

  step "crio_policy" {
    file {
      path    = "/etc/crio/crio.conf.d/90-conn3x-policy.conf"
      content = "[crio.image]\nsignature_policy = \"/usr/share/containers/policy.json\"\n"
    }
  }

  step "crio_dropin_dir" {
    directory {
      path = "/etc/systemd/system/crio.service.d"
    }
  }

  step "crio_dropin" {
    file {
      path    = "/etc/systemd/system/crio.service.d/conn3x-storage.conf"
      content = "[Service]\nEnvironment=CONTAINERS_STORAGE_CONF=/etc/crio/storage.conf\n"
    }
  }

  step "crio_reload" {
    service_action {
      action   = "daemon-reload"
      triggers = { dropin = conn3x_file.microshift__crio_dropin[each.key].revision }
    }
  }

  step "crio_restart" {
    service_action {
      name = "crio"
      triggers = {
        storage = conn3x_file.microshift__crio_storage[each.key].revision
        policy  = conn3x_file.microshift__crio_policy[each.key].revision
        dropin  = conn3x_file.microshift__crio_dropin[each.key].revision
      }
    }
  }

  # MicroShift's pods reach the host from 10.42.0.0/16, and its DNS from
  # 169.254.169.1. Only touches firewalld when it's running.
  step "firewalld" {
    command {
      command = "for p in '' --permanent; do firewall-cmd $p --zone=trusted --add-source=10.42.0.0/16 --add-source=169.254.169.1 && firewall-cmd $p --zone=public --add-port=6443/tcp || exit 1; done"
      unless  = "! systemctl -q is-active firewalld || { ${local.fw_check}; }"
    }
  }

  step "config_dir" {
    directory {
      path = "/etc/microshift"
    }
  }

  step "config" {
    file {
      path    = "/etc/microshift/config.yaml"
      content = yamlencode(var.config)
    }
  }

  step "running" {
    service {
      name    = "microshift"
      state   = "started"
      enabled = true
    }
  }

  # Restarts MicroShift when its config or its packages change.
  step "restart" {
    service_action {
      name     = "microshift"
      triggers = { config = sha256(yamlencode(var.config)), packages = local.packages }
    }
  }

  # The node turns Ready once the pod network is up, which takes a few
  # minutes on first start while images download.
  step "ready" {
    command {
      command = "for i in $(seq 60); do oc --kubeconfig ${local.kubeconfig} wait --for=condition=Ready node --all --timeout=10s 2>/dev/null && exit 0; sleep 5; done; exit 1"
      unless  = "oc --kubeconfig ${local.kubeconfig} wait --for=condition=Ready node --all --timeout=10s"
    }
  }
}
