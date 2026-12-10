# read-at.c, through which the dispatcher reads an agent's files. Its own
# derivation, so preflight's tests run the same build the dispatcher does.
{ lib, stdenv }:
stdenv.mkDerivation {
  pname = "night-shift-read-at";
  version = "1";
  src = ./read-at.c;
  dontUnpack = true;
  buildPhase = "$CC -O2 -Wall -Wextra -Werror -o night-shift-read-at $src";
  installPhase = "install -Dm755 night-shift-read-at $out/bin/night-shift-read-at";
  meta.platforms = lib.platforms.unix;
}
