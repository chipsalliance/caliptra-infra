# Licensed under the Apache-2.0 license

{
  config,
  lib,
  pkgs,
  user,
  rtool,
  fpga-boss,
  ...
}:
let
  fpga_service = import ../fpga-service.nix {
    inherit
      pkgs
      rtool
      fpga-boss
      user
      ;
  };
in
{
  config = lib.mkMerge [
    (fpga_service.mkVckSubsystemDev "zhalvorsen" {
      ftdi = "1-1.2.1.4";
      sdwire = "1-1.2.1.3";
    })
    (fpga_service.mkVckSubsystemDev "clundin" {
      ftdi = "1-1.2.1.2";
      sdwire = "1-1.2.1.1";
    })
    (fpga_service.mkVckSubsystemDev "swenson" {
      ftdi = "1-1.2.4";
      sdwire = "1-1.2.3";
    })
    (fpga_service.mkVckSubsystemJob "caliptra-kir-vck-5" {
      ftdi = "1-1.1";
      sdwire = "1-1.3";
    })
  ];
}
