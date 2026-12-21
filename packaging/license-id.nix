lib:
let
  render = license:
    if !builtins.isAttrs license then toString license
    else if (license.licenseType or "") == "compound" then
      "(" + lib.concatStringsSep " ${license.operator} " (map render license.licenses) + ")"
    else license.spdxId or license.shortName or "unknown";
in
render
