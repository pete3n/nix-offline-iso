# Fetches every input that a lock file pins. Returns each node's store path.
{ lockFile }:
let
  lock = builtins.fromJSON (builtins.readFile lockFile);
  # The root node has no source of its own.
  pinnedNames = builtins.filter (name: lock.nodes.${name} ? locked) (builtins.attrNames lock.nodes);
in
builtins.listToAttrs (
  map (name: {
    inherit name;
    # fetchTree returns lastModified, but does not accept it.
    value = (fetchTree (removeAttrs lock.nodes.${name}.locked [ "lastModified" ])).outPath;
  }) pinnedNames
)
