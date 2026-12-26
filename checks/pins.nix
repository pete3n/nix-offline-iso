# Lists every example target pin that differs from the root lock's pin.
# An empty string means that all locks agree.
let
  readLock = path: builtins.fromJSON (builtins.readFile path);
  hashOf =
    lock: input:
    let
      nodeName = lock.nodes.${lock.root}.inputs.${input} or null;
    in
    if nodeName == null then null else lock.nodes.${nodeName}.locked.narHash;

  rootLock = readLock ../flake.lock;
  variants = [
    "determinate-cli-offline"
    "nixos-cli-offline"
    "nixos-graphical-offline"
  ];
  sharedInputs = [
    "nixpkgs"
    "determinate"
  ];

  mismatches = builtins.concatMap (
    variant:
    let
      targetLock = readLock (../variants + "/${variant}/configs/flake/flake.lock");
      differs =
        input:
        let
          targetHash = hashOf targetLock input;
        in
        targetHash != null && targetHash != hashOf rootLock input;
    in
    map (input: "${variant}: ${input}") (builtins.filter differs sharedInputs)
  ) variants;
in
builtins.concatStringsSep "\n" mismatches
