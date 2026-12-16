# `nix run .#merge-gate`: preflight, then the builds it leaves out. See
# scripts/merge-gate.sh.
{
  callPackage,
  writeShellApplication,
  git,
  jq,
}:
writeShellApplication {
  name = "merge-gate";
  meta.description = "Preflight, then build every VM test and the x86 hosts' /etc";
  runtimeInputs = [
    (callPackage ../preflight { })
    git
    jq
  ];
  text = builtins.readFile ../../scripts/merge-gate.sh;
}
