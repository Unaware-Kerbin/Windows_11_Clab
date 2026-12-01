# Windows 11 for Containerlab

This directory is a [vrnetlab](https://github.com/srl-labs/vrnetlab) image, the same shape as `ubuntu/`. `make` installs a Windows 11 ISO into a qcow2 disk, then packs that disk into a Docker image. Containerlab starts the image with `kind: generic_vm`.

Nothing in this tree is tied to a username, a home directory, or how deep the checkout is nested. `make` finds the vrnetlab root by walking up from the Makefile until it sees `makefile.include` and `common/`. The install script finds its own directory from its path, including when that path is relative or a symlink.

The topology file does not need the qcow2 beside it. Containerlab only needs the image name.

## What `make` does

`make` (or `make build`) runs two steps:

1. `./install-windows.sh` installs Windows once and writes `windows11.qcow2` here.
2. The shared vrnetlab makefile copies that disk into `docker/` and builds the image.

The image name comes from the disk filename:

| Disk file | Image |
| --- | --- |
| `windows11.qcow2` | `vrnetlab/microsoft_windows:windows11` |

`make` does not reinstall when `build/INSTALLED` exists. `REBUILD=1 make build` deletes the disk and installs again.

## Dropping this into vrnetlab

Put this directory anywhere inside a vrnetlab clone. These are all valid:

```text
/home/<user>/vrnetlab/windows
/opt/lab/vrnetlab/microsoft/windows
/srv/src/vendor/vrnetlab/images/windows
```

`Makefile` does not use `../makefile.include`. It starts at its own directory and walks parents until one of them contains both `makefile.include` and `common/`. That directory is the root, at whatever absolute path the clone lives. `common/*.py` is copied from that root.

`makefile.include` in this checkout has the same walk. Upstream vrnetlab only checks `../common` and `../../common`, which breaks when an image sits deeper than two levels. The replacement walks parents until it finds `makefile.include` next to `common/`, so existing images at one or two levels still copy the same files.

`install-windows.sh` is located the same way. `bash /any/path/install-windows.sh` and a symlink to it both use the directory of the real script. A relative `WIN_ISO` or `WIN_DISK` that exists from the current directory is used as given. Otherwise it is taken next to the script.

```text
<vrnetlab root>/                 <- discovered, not hardcoded
  makefile.include
  makefile-sanity.include
  common/
  windows/                       <- or any deeper subdirectory
    Makefile
    install-windows.sh
    answer/
    docker/
      Dockerfile
      launch.py
```

Run `make` from this directory, or `make -C /path/to/this/directory` from anywhere. `make -f /path/to/this/directory/Makefile` from another directory also works: the Makefile changes to its own directory before it reads the shared vrnetlab rules, which use relative paths.

The parent `.gitignore` already ignores `*.iso`, `*.qcow2`, and `*.xml`. Leave the ISO and the installed disk untracked. Commit `Makefile`, `install-windows.sh`, `answer/`, and `docker/`.

Host packages used by the install, not by the running container:

```text
qemu-system-x86 qemu-utils ovmf swtpm swtpm-tools wimtools genisoimage
```

`/dev/kvm` has to be writable by the user running `make` (the `kvm` group). Mounting the ISO needs root. The script uses `sudo -n mount` and `sudo -n umount` when it is not already root, and it does not assume a particular username. Passwordless sudo for those two commands is enough. Running `make` as root also works.

Firmware is discovered. The search covers the Debian/Ubuntu paths (`/usr/share/OVMF`) and the Fedora/RHEL paths (`/usr/share/edk2/ovmf`, `/usr/share/qemu`). A Secure Boot CODE image is paired with the matching Microsoft VARS template. `OVMF_CODE` and `OVMF_VARS` skip the search.

## Paths

Every default is next to this Makefile. An absolute value is used as given. A relative value that already exists from the current directory is used as given. Any other relative value is resolved from this directory, then normalized (`..` and symlinks included).

| Variable | Default | Meaning |
| --- | --- | --- |
| `WIN_ISO` | the only `*.iso` in this directory | Installer ISO. Set this when the ISO lives outside the tree. |
| `WIN_DISK` | `windows11.qcow2` | Output disk. Its basename, lowercased, becomes the image tag. |
| `BUILD_DIR` | `build/` | Logs, TPM state, answer ISO, OVMF vars. |
| `OVMF_DIR` | distro default | Directory to search before the built-in list. |
| `OVMF_CODE`, `OVMF_VARS` | discovered | Firmware files. Set both, or neither. |
| `WIN_DISK_SIZE` | `64G` | Virtual size of a new disk. |
| `WIN_RAM` | `8192` | Install-time RAM in MiB. |
| `WIN_SMP` | `4` | Install-time vCPU count. |
| `WIN_VNC` | `127.0.0.1:71` | VNC listen address used only while installing. |
| `REBUILD` | unset | `REBUILD=1` throws the disk away and installs again. |

```bash
WIN_ISO=/srv/iso/Win11.iso make build
```

If several ISOs are in this directory and `WIN_ISO` is unset, the script uses the first name in sorted order and says so.

The installer uses `isoinfo` to read the expected size from the ISO header. Start the installer once the header is readable. It waits up to three hours for the file to reach the declared size, then checks the size again after 15 seconds. If the expected size cannot be read, the installer exits with an error.

## How the guest is installed

The install is unattended. `answer/make-unattend.py` writes `autounattend.xml`, and `genisoimage` packs it with `install.cmd` and `enable-dot1x.ps1` into `build/answer.iso`.

`wiminfo` reads `sources/install.wim` and picks an edition in this order: Pro, Pro for Workstations, Enterprise, Education, then the N and Home editions. The public setup key for that edition is written into the answer file. That key selects the edition. It does not activate Windows.

The guest is a local account, not a Microsoft account. Online account screens are hidden and the install NIC is restricted so OOBE cannot reach the network.

| Setting | Value |
| --- | --- |
| Computer name | `win11` |
| Local admin | `clab` / `clab@123` |
| Auto logon | 999 times, so a user 802.1X session exists after boot |
| Time zone | Eastern Standard Time |
| RDP | enabled, firewall group `remote desktop` allowed |
| Device encryption | off, so a new container TPM can still boot the disk |

Windows 11 setup is two QEMU boots. Both use KVM, q35, the OVMF pair above, a software TPM 2.0, an ICH9 AHCI disk, and an e1000e NIC. e1000e has an inbox Windows driver and passes EAPOL. Virtio disk and virtio NIC do not.

1. **Copy.** The ISO is the boot device. Windows boot manager waits on "Press any key to boot from CD", so the script sends Enter on the QEMU monitor for about 40 seconds and then stops. Setup applies the answer file and writes the disk. This boot uses `-no-reboot`. Success is a disk that grew past 1 GiB, not the QEMU exit code. Watch it on `vnc://127.0.0.1:5971` (display `:71`).
2. **Specialize.** The disk boots with the answer ISO still attached. Windows finishes specialize and OOBE, logs on as `clab`, runs `FirstLogonCommands`, and shuts down. The script waits up to 90 minutes for that shutdown.

`FirstLogonCommands` runs `install.cmd`, which runs `enable-dot1x.ps1 -Install`. The script copies itself to `C:\ProgramData\clab\enable-dot1x.ps1` and registers a machine startup script. On every boot the startup script starts the Wired AutoConfig service (`dot3svc`) and applies a wired LAN profile to every Ethernet adapter except the first one. The first adapter is the Containerlab management NIC and stays open for RDP.

The profile is PEAP (EAP type 25) with MSCHAPv2 (type 26), user authentication, server certificate validation off, and `OneXEnforced` false. No RADIUS password is stored. The logged-on user types it when the switch challenges.

After phase 2 the disk is compacted with `qemu-img convert -c`. `build/INSTALLED` marks it done.

If phase 1 finished and phase 2 did not, the next `make` keeps the disk and starts at phase 2. `REBUILD=1` starts over, including a new TPM.

## How Containerlab runs it

`docker/Dockerfile` starts from `ghcr.io/srl-labs/vrnetlab-base:0.3.0`, adds `swtpm`, and copies the qcow2 and `launch.py`. The base image already contains QEMU and OVMF. The disk is not resized. The Ubuntu image shrinks its disk to 4 GB; this one must not.

`docker/launch.py` is the container entrypoint. On each container start it:

- finds whichever `*.qcow2` was copied into `/`
- boots q35 with KVM, host CPU, 4 vCPU, and 8192 MiB, unless `QEMU_SMP` and `QEMU_MEMORY` say otherwise
- attaches the disk through ICH9 AHCI, because the install wrote an AHCI Windows bootloader
- loads the same OVMF pair, copying the VARS template to `/OVMF_VARS_4M.fd` once per container
- starts a fresh `swtpm` state under `/tpm` (no endorsement certificate, because the host CA directory is not writable)
- uses e1000e for every NIC
- forwards TCP 22 and 3389 from the Containerlab management address into the guest
- marks the node healthy immediately, because Windows never prints a Linux `login:` on the serial port

The management NIC is QEMU user networking inside the container: the guest is `10.0.0.15/24` via DHCP, and the container side is `10.0.0.2`. Containerlab places the container on the lab management bridge (this lab uses `172.20.20.0/24`). Data interfaces are `eth1` and up. The default link mode is `tc`, which forwards EAPOL.

There is no VNC on a running lab node. VNC exists only during `install-windows.sh`.

A lab file can live anywhere. This is enough:

```yaml
name: windows
topology:
  nodes:
    win11:
      kind: generic_vm
      image: vrnetlab/microsoft_windows:windows11
      env:
        QEMU_MEMORY: 8192
        QEMU_SMP: 4
  links: []
```

Deploy with `containerlab deploy -t <that file>`. The qcow2 stays in this directory for the next image build. It is already inside the Docker image the lab uses.

## Reaching the desktop

RDP to the node's management address, port 3389, as `clab` / `clab@123`. From a machine that is not the Containerlab host, forward the port:

```bash
ssh -L 3389:<management-address>:3389 <containerlab-host>
```

Then connect a Remote Desktop client to `localhost`.

The Containerlab editor action that opens a browser looks for a Docker-published port and requests `http://localhost:<that port>`. This image does not publish a Docker port, and RDP is not HTTP, so that action reports that no exposed ports were found. That is expected. Use RDP.

## Rebuild

```bash
REBUILD=1 make build
```

Run it from this directory, on the host that has the ISO, KVM, and the packages above. The Docker image is built on that host. A lab file on another machine can use the image only after the image is present there too.
