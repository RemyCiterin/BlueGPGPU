{ pkgs ? import <nixpkgs> {} }:

let
  pkgsCross = import pkgs.path {
    localSystem = pkgs.stdenv.buildPlatform.system;
    crossSystem = {
      config = "riscv32-none-elf";
      libc = "newlib-nano";
      #libc = "newlib";
      gcc.arch = "rv32ima";
    };
  };
in

pkgs.mkShell {
  buildInputs = [
    pkgs.libelf
    pkgs.verilator
    pkgs.iverilog
    pkgs.gtkwave
    pkgs.openfpgaloader
    #pkgsCross.buildPackages.gcc
    pkgs.pkgsCross.riscv32-embedded.buildPackages.binutils
    pkgs.zig
    pkgs.qemu

    pkgs.SDL2

    pkgs.yosys
    pkgs.nextpnr
    pkgs.trellis
    pkgs.screen
    pkgs.sail-riscv

    pkgs.graphviz

    pkgs.fujprog

    pkgs.python312Packages.matplotlib
    pkgs.python312Packages.numpy

    pkgs.bluespec
 ];

  shellHook = ''
    export BLUESPECDIR=${pkgs.bluespec}/lib
    '';
}
