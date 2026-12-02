# circuit-microshift

[![Conn3x grade](https://conn3x.org/circuits/microshift/grade.svg)](https://conn3x.org/circuits/microshift/grade)

A Conn3x circuit that turns a Rocky Linux 10 box into a single-node MicroShift cluster: the small, edge-sized cut of OpenShift, with the OpenShift router, `Route` objects and the `oc` client, on one small machine.

It installs the community build from [microshift-io](https://github.com/microshift-io/microshift), which packages upstream MicroShift on top of OKD. That's not Red Hat's product and it carries no Red Hat support. If you need supported OpenShift, Red Hat sells it as Red Hat Device Edge; this circuit is for homelabs, test rigs and learning OpenShift without a full cluster.

## Usage

```hcl
module "microshift" {
  source = "github.com/conn3xorg/circuit-microshift?ref=v0.4.0"

  hosts                = { node = "203.0.113.10" }
  ssh_private_key_file = "~/.ssh/id_ed25519"

  config = {
    apiServer = { subjectAltNames = ["203.0.113.10"] }
  }
}
```

Run `conn3x init` and `conn3x apply`. On a 4-CPU cloud host the first apply took about five minutes, and it finishes once the node is Ready. A second `conn3x plan` says `No changes.`

Then fetch a kubeconfig that points at the address you put in `subjectAltNames`:

```sh
scp root@203.0.113.10:/var/lib/microshift/resources/kubeadmin/203.0.113.10/kubeconfig .
oc --kubeconfig kubeconfig get pods -A
```

The API listens on port 6443, and the OpenShift router serves `Route`s on 80 and 443 of every address the host has. Anyone who can reach 6443 and holds that kubeconfig is cluster admin, so keep the host on your own network or put a firewall in front of it. firewalld on the host doesn't fence the router: with it running, a `Route` still answered on port 80 from outside, because the router's port mapping is handled before firewalld's zones see the traffic.

## What it does

On each host, in order:

1. Stops with an error that says so if the host is named `localhost`, before installing anything. MicroShift puts the host's name in its certificates and won't start with that one, and some cloud images boot as `localhost` when nothing sets a name. `node.hostnameOverride` doesn't get around it, so give the host a name first.
2. Installs `kernel-modules-extra`. Cloud images often ship only `kernel-modules-core`, and kube-proxy needs `xt_conntrack` and `xt_comment` from the extra set. Without them the pod network never comes up. If the host isn't running its newest kernel, see [Hosts that haven't rebooted](#hosts-that-havent-rebooted).
3. Loads `nf_conntrack` now and at boot, through `/etc/modules-load.d/microshift.conf`.
4. Raises `fs.inotify.max_user_watches` and `fs.inotify.max_user_instances`, as MicroShift asks.
5. Downloads the release's `microshift-rpms-x86_64.tgz` to `/var/lib/conn3x-microshift`, checks it against its SHA-256 and unpacks it.
6. Adds OpenShift's 4.20 dependency repository, with Red Hat's release key, and downloads the RPMs in `dependency_rpms`, checking each against its SHA-256.
7. Installs `microshift` and `microshift-kindnet` from the unpacked release in one dnf transaction, together with the `dependency_rpms` files and `cri-o`, `cri-tools`, `runc` and `openshift-clients` (the `oc` client) from OpenShift's repository. It runs again whenever `release` or `dependency_rpms` changes.
8. Points cri-o at a storage configuration of its own, `/etc/crio/storage.conf`, through a `crio.service` drop-in. The cri-o build MicroShift uses won't start with the `storage.conf` Rocky Linux 10.3 ships, which leaves out `runroot` and `graphroot`, and exits with `runroot must be set`. The file sets podman's own defaults, `/var/lib/containers/storage` and `/run/containers/storage` on `overlay`, so podman's configuration stays as it was. The same release moved `policy.json` to `/usr/share/containers`, where this cri-o doesn't look, so `/etc/crio/crio.conf.d/90-conn3x-policy.conf` points it there. Without that, no pod starts.
9. If firewalld is running, trusts `10.42.0.0/16` (the pods) and `169.254.169.1` (cluster DNS), and opens 6443/tcp. If it isn't running, leaves the firewall alone.
10. Writes `config` to `/etc/microshift/config.yaml`.
11. Starts and enables `microshift`, and restarts it when `config`, `release` or `dependency_rpms` changes.
12. Waits up to 15 minutes for the node to turn Ready.

The pod network is kindnet, not OVN-Kubernetes. No storage driver is installed, so a `PersistentVolumeClaim` stays pending until you add one.

### Where the packages come from

MicroShift needs cri-o, cri-tools, runc and `oc` built for OpenShift, plus `containernetworking-plugins`, none of which Rocky Linux 10 ships in that form.

The OpenShift four come from OpenShift's dependency mirror, [`4.20-el9-beta`](https://mirror.openshift.com/pub/openshift-v4/x86_64/dependencies/rpms/4.20-el9-beta/), which the circuit adds as a dnf repository named `openshift-4.20-dependencies`, with `gpgcheck=1` and Red Hat's release key 2 (fingerprint `567E 347A D004 4ADE 55BA 8A5F 199E 2F91 FD43 1D51`, kept in [files/](files)). dnf refuses any package from it that key didn't sign. That mirror keeps only the newest build of each package, which is what used to break this circuit: it pinned file URLs, and every time a build rolled over, the URL answered 404 and the apply failed. Now dnf takes whichever 4.20 build is there.

What the circuit installs by URL is unsigned, so a SHA-256 vouches for it instead. That's the microshift-io release tarball, pinned in `release`, and `containernetworking-plugins` from CentOS Stream's build system, pinned in `dependency_rpms`. A swapped or tampered file fails the apply instead of landing on your host. The build system keeps old builds, so that pin doesn't go stale the way the mirror's did. The MicroShift packages themselves, including the ones it pulls in from the same release such as `microshift-selinux`, come from the unpacked tarball, so its checksum covers them too. Everything else, such as `crun` and `podman`, comes from your host's signed repositories.

The repository stays on the host after the apply, so a `dnf upgrade` brings in newer 4.20 builds of the four, as it would from any repository you add.

### Upgrading from v0.3

Nothing to change if you left `dependency_rpms` alone. The first apply adds the repository, runs the install once more (dnf finds everything already there) and restarts MicroShift once, since `dependency_rpms` changed.

Passed your own `dependency_rpms` with all five entries? That still works: a file you list for cri-o, cri-tools, runc or `openshift-clients` is installed instead of the repository's build. But those four URLs will 404 again the next time the mirror moves on, so drop them and keep only `containernetworking-plugins`.

### What it doesn't do

- More than one node. MicroShift is single-node by design.
- Ubuntu, Debian, Fedora, aarch64, or Rocky Linux 9. The plan fails on any host that isn't x86_64 Rocky Linux 10, AlmaLinux 10 or RHEL 10, and only Rocky Linux 10 has been tried.
- Storage (TopoLVM), Operator Lifecycle Manager or OVN-Kubernetes. microshift-io ships them as extra packages; this circuit doesn't install them.
- Tested upgrades. Changing `release` installs from the new tarball and restarts MicroShift, but no upgrade between two releases has been tried.
- Removal. Deleting the module leaves MicroShift running. `microshift-cleanup-data --all` and `dnf remove 'microshift*'` take it off.

### Hosts that haven't rebooted

Rocky's repositories carry `kernel-modules-extra` for the newest kernel only. So on a host that has updated its kernel but not rebooted, or a cloud image a few months old, the package for the kernel it's running is already gone. The circuit installs it for the newest kernel instead, pulling that kernel in if it isn't there yet. But modules load only into the kernel they were built for, so MicroShift can't use them until the host boots it.

What happens next is your call. By default the apply stops there, before anything of MicroShift's is installed, and tells you which kernel to boot:

```
This host runs kernel 6.12.0-211.16.1.el10_2.0.1.x86_64, and the modules MicroShift needs are installed for 6.12.0-264.21.1.el10_3.x86_64. Reboot into 6.12.0-264.21.1.el10_3.x86_64, then apply again, or set reboot_for_kernel = true to have the circuit reboot it.
```

Reboot when it suits you and apply again. Or set `reboot_for_kernel = true`, and the circuit reboots the host itself, waits up to 15 minutes for it to come back and carries on. Either way, a host already running its newest kernel never reboots, and the second plan has no changes.

## Inputs

| Name | Type | Default | Description |
| --- | --- | --- | --- |
| `hosts` | any | Required | Hosts to configure, by name. Each value is an address, such as `"203.0.113.10"`, or a host object such as `{ address = "203.0.113.10", host_key = "ssh-ed25519 AAAA..." }`. A host object can also set `user`, `port`, `private_key_file` and `jump_hosts`. The two forms can be mixed. |
| `ssh_user` | string | `"root"` | User to log in as. |
| `ssh_port` | number | `22` | SSH port. |
| `ssh_private_key_file` | string | `null` | Path to a private key. When null, Conn3x uses the SSH agent. |
| `ssh_known_hosts_file` | string | `null` | known_hosts file to check host keys against. When null, `~/.ssh/known_hosts`. Not used for a host object with `host_key`. |
| `ssh_become` | bool | `false` | Run commands as root through sudo. Set it when `ssh_user` isn't root. |
| `reboot_for_kernel` | bool | `false` | Reboot a host that isn't running the kernel `kernel-modules-extra` is installed for, then carry on. When false, the apply stops there and names the kernel to reboot into. See [Hosts that haven't rebooted](#hosts-that-havent-rebooted). |
| `config` | any | `{}` | Settings for `/etc/microshift/config.yaml`, such as `{ apiServer = { subjectAltNames = ["203.0.113.10"] } }`. MicroShift restarts when they change. |
| `release` | object | 4.20.0 | The microshift-io release: `tag`, and the `sha256` of its `microshift-rpms-x86_64.tgz`. The default is `4.20.0_g153ff0ca9_4.20.0_okd_scos.16`, the newest release that isn't an early candidate. |
| `dependency_rpms` | map(object) | containernetworking-plugins 1.9.1 | RPMs to install by URL alongside MicroShift, by name, each with a `url` and `sha256`. The default matches the default `release`. cri-o, cri-tools, runc and `oc` come from OpenShift's repository; an entry here for one of them installs that file instead. |

## Outputs

| Name | Description |
| --- | --- |
| `kubeconfig_path` | Path on each host of the admin kubeconfig, which talks to the API on localhost. |
| `remote_kubeconfig_dir` | Directory on each host holding one admin kubeconfig per hostname and per name in `config.apiServer.subjectAltNames`, for use from other machines. |

## Requirements

Requires Conn3x v0.28.0 or later. MicroShift asks for at least 2 CPUs, 2 GB of memory and 10 GB of free disk; it was tested with 4 CPUs and 8 GB. Each host also needs systemd and outbound HTTPS to GitHub, `mirror.openshift.com`, `kojihub.stream.centos.org`, `quay.io` and your distribution's mirrors.

## Tested on

Rocky Linux 10 only. MicroShift needs a kernel of its own, which the containers the other circuits test in can't give it, so CI applies [examples/local](examples/local) to a Rocky Linux 10 VM under KVM on amd64 instead, with 4 CPUs and 8 GB of memory. That VM boots an older kernel than Rocky's repositories carry modules for, so CI first applies without `reboot_for_kernel` and checks the apply stops with the reboot message, then applies with it, which reboots the VM and carries on. It checks that the second plan has no changes, deploys an app with a Service and a `Route`, and fetches it from the runner through the router. Then it reboots the VM, fetches the app again and plans again with no changes.

It was also applied by hand to a DigitalOcean droplet with 4 CPUs and 8 GB of memory and SELinux enforcing.

From a fresh droplet, the first apply took about five minutes and the second plan had no changes. A `whoami` deployment exposed through a `Route` answered on port 80, `oc` worked from another machine with the kubeconfig for the `subjectAltNames` address, and a pod resolved a service name through cluster DNS. The same checks passed after starting firewalld and applying again, and again after a reboot, where the second plan stayed clean. The audit log had no denials at any point.

## License

MPL-2.0. See [LICENSE](LICENSE). MicroShift is Apache-2.0.
