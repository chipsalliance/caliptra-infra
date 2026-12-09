# `caliptra_fpga_hcd` Linux USB 2.0 Host Controller Driver

`caliptra_fpga_hcd.ko` registers the Caliptra 2.2 FPGA wrapper's in-fabric
USB 2.0 High-Speed ULPI host engine (`caliptra_fpga_ulpi_host`, default physical
base `0xA401_4000`) as a single-port High-Speed USB 2.0 root hub under Linux
`usbcore`.

With this module loaded after programming a USB-enabled segmented bitstream:
- Linux `usbcore` performs VBUS attach, High-Speed bus reset + Chirp handshake,
  and standard Chapter 9 enumeration automatically.
- Standard userspace USB tools (`lsusb`, `libusb`, `usbmon`) and
  `caliptra-mcu-usb-recovery` interact with the Caliptra 2.2 USB device
  identically to physical silicon.

## Limitations & Bitstream Compatibility

- **64-byte maximum packet size:** `caliptra_fpga_ulpi_host` provides 64-byte
  `TX_BUF` and `RX_BUF` windows (`CFHCD_MAX_PKT = 64`), so `caliptra_fpga_hcd`
  only supports control, bulk, and interrupt endpoints with
  `wMaxPacketSize <= 64` (larger endpoints, such as standard 512-byte High-Speed
  bulk endpoints, are rejected with `-EINVAL`, and isochronous transfers return
  `-ENOSYS`).
- **Auto-SOF command admission (`caliptra-infra#98`):** Bitstreams built with
  `caliptra-infra#98` queue software `HOST_CMD` writes arriving during an
  autonomous SOF. To remain safe on older bitstreams without `#98`, `cfhcd_exec`
  also pauses `CTRL_AUTO_SOF_EN` before waiting for idle and submitting
  `HOST_CMD`, then restores the saved `HOST_CTRL` value on every exit path.

## NixOS FPGA SD Image Packaging

`nix/kernel.nix` compiles `caliptra_fpga_hcd.ko` against `linux-xlnx`, and
`nix/configuration.nix` includes it via `boot.extraModulePackages` for VCK-190
images so it can be loaded and unloaded on demand:

```shell
sudo modprobe caliptra_fpga_hcd
sudo modprobe -r caliptra_fpga_hcd
```

`caliptra_fpga_hcd` is intentionally not auto-loaded at OS boot because its
root-hub status timer polls `0xA401_4008` every 100 ms; load it after
programming a USB-capable bitstream and unload it before AXI resets or
bitstream reloads.

## Building & Testing

Build the kernel module via Nix:

```shell
cd ci-tools/fpga-image
nix build path:.#caliptra-fpga-hcd
```

Run the focused host C regression suite (exercises `cfhcd_exec` Auto-SOF
serialization, interrupt-NAK scheduling, IN duplicate toggle discard, and
zero-length / `URB_ZERO_PACKET` transfers directly against
`caliptra_fpga_hcd.c`):

```shell
cd ci-tools/fpga-image/caliptra_fpga_hcd
make test
```

Or cross-compile the kernel module manually against a VCK-190 kernel build
directory:

```shell
cd ci-tools/fpga-image/caliptra_fpga_hcd
make KDIR=/path/to/vck190-kbuild ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-
```
