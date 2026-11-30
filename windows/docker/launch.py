#!/usr/bin/env python3

import datetime
import logging
import os
import re
import shutil
import signal
import subprocess
import sys
import time

import vrnetlab


def handle_SIGCHLD(signal, frame):
    os.waitpid(-1, os.WNOHANG)


def handle_SIGTERM(signal, frame):
    sys.exit(0)


signal.signal(signal.SIGINT, handle_SIGTERM)
signal.signal(signal.SIGTERM, handle_SIGTERM)
signal.signal(signal.SIGCHLD, handle_SIGCHLD)

TRACE_LEVEL_NUM = 9
logging.addLevelName(TRACE_LEVEL_NUM, "TRACE")


def trace(self, message, *args, **kws):
    if self.isEnabledFor(TRACE_LEVEL_NUM):
        self._log(TRACE_LEVEL_NUM, message, args, **kws)


logging.Logger.trace = trace


def find_ovmf():
    """Locate a CODE/VARS pair. OVMF_CODE and OVMF_VARS override the search."""
    code = os.environ.get("OVMF_CODE")
    vars_src = os.environ.get("OVMF_VARS")
    if code or vars_src:
        if code and vars_src and os.path.exists(code) and os.path.exists(vars_src):
            return code, vars_src
        raise FileNotFoundError("OVMF_CODE and OVMF_VARS must both exist")

    names = [
        ("OVMF_CODE_4M.secboot.fd", "OVMF_VARS_4M.ms.fd"),
        ("OVMF_CODE_4M.secboot.fd", "OVMF_VARS_4M.fd"),
        ("OVMF_CODE.secboot.fd", "OVMF_VARS.ms.fd"),
        ("OVMF_CODE_4M.ms.fd", "OVMF_VARS_4M.ms.fd"),
        ("OVMF_CODE_4M.fd", "OVMF_VARS_4M.fd"),
        ("OVMF_CODE.fd", "OVMF_VARS.fd"),
    ]
    dirs = []
    if os.environ.get("OVMF_DIR"):
        dirs.append(os.environ["OVMF_DIR"])
    dirs.extend(
        [
            "/usr/share/OVMF",
            "/usr/share/ovmf",
            "/usr/share/edk2/ovmf",
            "/usr/share/edk2/ovmf/x64",
            "/usr/share/qemu",
        ]
    )
    for directory in dirs:
        for code_name, vars_name in names:
            code = os.path.join(directory, code_name)
            vars_src = os.path.join(directory, vars_name)
            if os.path.exists(code) and os.path.exists(vars_src):
                return code, vars_src
    raise FileNotFoundError("OVMF firmware is not installed in this image")


class Windows_vm(vrnetlab.VM):
    def __init__(self, hostname, username, password, nics, conn_mode):
        disk_image = None
        for entry in os.listdir("/"):
            if entry.endswith(".qcow2") and "overlay" not in entry:
                disk_image = "/" + entry
        if disk_image is None:
            raise FileNotFoundError("no Windows qcow2 found in /")

        super().__init__(
            username,
            password,
            disk_image=disk_image,
            ram=8192,
            cpu="host",
            smp="4",
            driveif="virtio",
            provision_pci_bus=False,
        )
        self.hostname = hostname
        self.num_nics = nics
        self.conn_mode = conn_mode
        # e1000e is an inbox Windows driver and passes EAPOL for 802.1X.
        self.nic_type = "e1000e"
        if 3389 not in self.mgmt_tcp_ports:
            self.mgmt_tcp_ports.append(3389)
        self._use_ahci_disk()
        self._enable_uefi()
        self._enable_tpm()

    def _use_ahci_disk(self):
        """The unattended install boots from ICH9 AHCI, so runtime must match."""
        for index, arg in enumerate(self.qemu_args):
            if arg != "-drive" or index + 1 >= len(self.qemu_args):
                continue
            spec = self.qemu_args[index + 1]
            if ".qcow2" not in spec:
                continue
            filename = None
            for part in spec.split(","):
                if part.startswith("file="):
                    filename = part.split("=", 1)[1]
            if not filename:
                continue
            self.qemu_args[index + 1] = f"if=none,id=windisk,file={filename},format=qcow2"
            self.qemu_args.extend(
                [
                    "-device",
                    "ich9-ahci,id=ahci",
                    "-device",
                    "ide-hd,drive=windisk,bus=ahci.0",
                ]
            )
            return
        raise RuntimeError("Windows disk was not added to the QEMU arguments")

    def _enable_uefi(self):
        code, vars_src = find_ovmf()
        vars_dst = "/OVMF_VARS_4M.fd"
        if not os.path.exists(vars_dst):
            shutil.copy(vars_src, vars_dst)
        for index, arg in enumerate(self.qemu_args):
            if arg == "-machine":
                self.qemu_args[index + 1] = "q35"
                break
        self.qemu_args.extend(
            [
                "-drive",
                f"if=pflash,format=raw,readonly=on,file={code}",
                "-drive",
                f"if=pflash,format=raw,file={vars_dst}",
            ]
        )

    def _enable_tpm(self):
        os.makedirs("/tpm", exist_ok=True)
        if not os.path.exists("/tpm/tpm2-00.permall"):
            subprocess.check_call(
                [
                    "swtpm_setup",
                    "--tpm2",
                    "--tpm-state",
                    "/tpm",
                    "--lock-nvram",
                ]
            )
        sock = "/tpm/swtpm.sock"
        if os.path.exists(sock):
            os.remove(sock)
        subprocess.Popen(
            [
                "swtpm",
                "socket",
                "--tpm2",
                "--tpmstate",
                "dir=/tpm",
                "--ctrl",
                f"type=unixio,path={sock}",
                "--pid",
                "file=/tpm/swtpm.pid",
                "--daemon",
            ]
        )
        for _ in range(50):
            if os.path.exists(sock):
                break
            time.sleep(0.1)
        else:
            raise RuntimeError("swtpm socket did not appear")
        self.qemu_args.extend(
            [
                "-chardev",
                f"socket,id=chrtpm,path={sock}",
                "-tpmdev",
                "emulator,id=tpm0,chardev=chrtpm",
                "-device",
                "tpm-tis,tpmdev=tpm0",
            ]
        )

    def bootstrap_spin(self):
        """Windows has no serial login prompt. QEMU staying up is the ready check."""
        if self.spins == 0:
            self.logger.info(
                "Windows guest is booting; startup so far %s",
                datetime.datetime.now() - self.start_time,
            )
        self.running = True
        self.spins += 1


class Windows(vrnetlab.VR):
    def __init__(self, hostname, username, password, nics, conn_mode):
        super().__init__(username, password)
        self.vms = [Windows_vm(hostname, username, password, nics, conn_mode)]


if __name__ == "__main__":
    import argparse

    parser = argparse.ArgumentParser(description="Boot a Windows 11 vrnetlab VM")
    parser.add_argument("--trace", action="store_true", help="enable trace level logging")
    parser.add_argument("--username", default="clab", help="Username")
    parser.add_argument("--password", default="clab@123", help="Password")
    parser.add_argument("--hostname", default="win11", help="VM hostname")
    parser.add_argument("--nics", type=int, default=16, help="Number of NICs")
    parser.add_argument(
        "--connection-mode",
        default=os.environ.get("CONNECTION_MODE", "tc"),
        help="Datapath mode. Containerlab uses tc.",
    )
    args = parser.parse_args()

    logging.basicConfig(
        format="%(asctime)s: %(module)-10s %(levelname)-8s %(message)s"
    )
    logger = logging.getLogger()
    logger.setLevel(1 if args.trace else logging.DEBUG)

    Windows(
        args.hostname,
        args.username,
        args.password,
        args.nics,
        args.connection_mode,
    ).start()
