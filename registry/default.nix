# Registry artifact renderer for netboot clusters.
#
# Consumes a "cluster" value holding site-level settings plus the node
# registry, and produces a content-addressed tree (linkFarm) of deployable
# artifacts:
#
#   etc-hosts.managed   managed block for /etc/hosts (marker-delimited)
#   exports.managed     managed block for /etc/exports (marker-delimited)
#   persistent-dirs     manifest of per-node persistent directories to
#                       materialize
#   machine-ids         manifest of declared per-node machine identities
#   admin-users         manifest of local admin account names (cluster
#                       adminUsers) consumed by the shared-shadow render
#   persistent-wants    per-node activation of cluster feature units, one
#                       wants-symlink line per entry
#                       (<mac> <node> <linkname> <node-side-target>)
#   persistent/<mac>/...  per-node persistent files, rootfs-layout paths:
#                       mount units for disk entries beyond the house
#                       mountbylabel pattern, and NetworkManager keyfiles
#                       for the private fabric
#   nixos-paths         TFTP/HTTP tree locations for the PXE artifacts
#   pxelinux.cfg/<profile>     shared menu, per pxe profile in use
#   pxe-symlinks        manifest of hexip -> shared-menu symlinks to manage
#   nixos-netboot/dispatch.ipxe    shared iPXE MAC dispatcher
#   nixos-netboot/by-mac/<mac>.ipxe  per-node iPXE chain script (HTTP tree)
#   ipxe.lkrn                  pxelinux->iPXE chainloader (nixpkgs ipxe)
#
# Cluster value shape (site data lives in the private cluster repo):
#
#   {
#     site           = "example_site";
#     domain         = "node.example";   # netboot node DNS domain
#     ipmiDomain     = "bmc.example";    # BMC DNS domain
#     ipmiSuffix     = "x";              # BMC name = <node-name> + suffix
#     sitePrefix     = "ex";             # optional; renders <prefix>-<name> aliases
#     nfsServer      = "10.0.0.1";
#     persistentRoot = "/srv/nixos/persistent";
#     nodes = {
#       <name> = {
#         mac     = "aa:bb:cc:dd:ee:ff";  # primary NIC: DHCP + PXE + persistent
#         ip      = "10.0.0.n";           #   persistent key; required, no placeholders
#         ipmi    = { mac = "..."; ip = "10.0.1.n"; };    # optional BMC
#         role    = "compute";            # free-form; "head" = no /persistent
#         pxe     = null;                 # null = no PXE file managed yet
#         aliases = [ "oldname" ];        # optional extra DNS names
#         disks   = [                     # optional; per-node local-disk mounts
#                                           { label = "buf1"; }                  # house pattern: /<label>
#                                           { label = "buf1"; mount = "/buf1ro";
#                                             options = [ "ro" ]; }              # special: per-node file
#         ];
#         fabrics = [                     # optional; private-fabric NM keyfiles
#                                           { mac = "aa:bb:cc:dd:ee:ff";   # factory MAC (how NM finds the port)
#                                             clonedMac = "02:02:0a:0a:0a:08"; # optional house-assigned MAC
#                                             address = "10.10.10.3/24";
#                                             mtu = 9000; id = "netboot-fabric"; }
#         ];
#       };
#     };
#   }
#
# Design rules enforced here:
#   * MACs are normalized (trimmed, lowercased, '-' -> ':') BEFORE uniqueness
#     asserts, so case/separator variants can't masquerade as distinct hosts.
#   * A node with a missing or malformed MAC/IP is a BUILD-TIME ERROR. The
#     registry never emits placeholder entries (# TBD etc.).
#   * Identity is the functional name plus the primary MAC. Canonical names
#     are not part of the schema; anything worth keeping can ride `aliases`.

{ cluster }:

let
  pkgs = import <nixpkgs> { };
  lib = pkgs.lib;

  nodes = cluster.nodes;
  nodeNames = lib.sort (a: b: a < b) (builtins.attrNames nodes);

  fail = msg: builtins.throw "registry: ${msg}";

  # ---- small helpers ------------------------------------------------------

  trim = s: lib.strings.trim s;

  # Normalize a MAC: trim whitespace, lowercase, dashes -> colons.
  normMac = s: lib.toLower (lib.replaceStrings [ "-" ] [ ":" ] (trim (toString s)));

  macOk = m:
    lib.strings.match "([0-9a-f]{2}:){5}[0-9a-f]{2}" m != null;

  # String octet -> int (no builtins.parseInt in this Nix).
  digitVal = c:
    lib.head (lib.filter
      (i: lib.elemAt (lib.stringToCharacters "0123456789") i == c)
      (lib.range 0 9));
  toInt = s: lib.foldl' (acc: c: acc * 10 + digitVal c) 0 (lib.stringToCharacters s);

  hexDigits = lib.stringToCharacters "0123456789ABCDEF";
  hexByte = n: lib.elemAt hexDigits (n / 16) + lib.elemAt hexDigits (lib.mod n 16);

  # dotted-quad IPv4 -> 8-char uppercase hex, pxelinux.cfg style (10.0.0.75 ->
  # 0A00004B).
  hexip = ip:
    lib.concatMapStrings (o: hexByte (toInt (trim o))) (lib.splitString "." ip);

  # Left-pad-ish: pad s with spaces to at least w columns.
  pad = w: s: s + lib.concatStrings (lib.replicate (lib.max 0 (w - lib.stringLength s)) " ");

  assertUnique = what: list:
    assert lib.assertMsg
      (lib.length (lib.unique list) == lib.length list)
      "registry: duplicate ${what}: ${lib.concatStringsSep ", " list}";
    true;

  # ---- per-node validation -------------------------------------------------

  checkNode = name: n:
    let
      mac = if n.mac or null == null then "" else normMac n.mac;
      ip = if n.ip or null == null then "" else trim (toString n.ip);
      hasIpmi = n.ipmi or null != null;
      imac = if hasIpmi then normMac n.ipmi.mac else "";
      iip = if hasIpmi then trim (toString n.ipmi.ip) else "";
      nameOk = lib.strings.match "[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?" name != null;
      mid = n.machineId or null;
      prof = n.imageProfile or null;
      knownProfiles =
        if cluster ? nixos then cluster.nixos.imageProfiles or null else null;
    in
    assert lib.assertMsg nameOk
      "registry: node name '${name}' is not a valid hostname";
    assert lib.assertMsg (mid == null || lib.strings.match "[0-9a-f]{32}" mid != null)
      "registry: node ${name}: machineId must be exactly 32 lowercase hex chars ('${toString mid}') -- the format machine-id(5) requires";
    assert lib.assertMsg (prof == null || lib.strings.match "[A-Za-z0-9][A-Za-z0-9._-]*" prof != null)
      "registry: node ${name}: malformed imageProfile name ('${toString prof}')";
    assert lib.assertMsg (knownProfiles == null || prof == null || lib.elem prof knownProfiles)
      "registry: node ${name}: imageProfile '${toString prof}' is not in cluster.nixos.imageProfiles (${toString knownProfiles})";
    assert lib.assertMsg (macOk mac)
      ("registry: node ${name}: missing or malformed primary MAC ('${mac}'). " +
        "DHCP, PXE and persistent storage all key on it; the registry never " +
        "emits placeholder entries -- supply the real MAC in the node data.");
    assert lib.assertMsg (lib.strings.match "[0-9.]+" ip != null && ip != "")
      "registry: node ${name}: missing or malformed IP ('${ip}')";
    if hasIpmi then
      assert lib.assertMsg (macOk imac)
        "registry: node ${name}: malformed IPMI MAC ('${imac}')";
      assert lib.assertMsg (lib.strings.match "[0-9.]+" iip != null && iip != "")
        "registry: node ${name}: missing or malformed IPMI IP ('${iip}')";
      n
    else
      n;

  checkedNodes = lib.mapAttrs checkNode nodes;

  # Global uniqueness across the whole registry.
  ethMacs = map (n: normMac n.mac) (lib.attrValues checkedNodes);
  ethIps = map (n: trim n.ip) (lib.attrValues checkedNodes);
  ipmiNodes = lib.filter (n: n.ipmi or null != null) (lib.attrValues checkedNodes);
  ipmiMacs = map (n: normMac n.ipmi.mac) ipmiNodes;
  ipmiIps = map (n: trim n.ipmi.ip) ipmiNodes;

  assertUniqueness = [
    (assertUnique "primary MACs" ethMacs)
    (assertUnique "primary IPs" ethIps)
    (assertUnique "IPMI MACs" ipmiMacs)
    (assertUnique "IPMI IPs" ipmiIps)
    (assertUnique "MACs (all interfaces)" (ethMacs ++ ipmiMacs ++ fabricMacs))
  ];

  # ---- /etc/hosts block ----------------------------------------------------

  # BMC name: <node><ipmiSuffix> unless the node overrides it.
  ipmiName = name: n: n.ipmi.name or "${name}${cluster.ipmiSuffix or "x"}";

  nodeHostLine = name:
    let
      n = checkedNodes.${name};
      names =
        [ "${name}.${cluster.domain}" ]
        ++ lib.optional (cluster.sitePrefix or null != null)
          "${cluster.sitePrefix}-${name}.${cluster.domain}"
        ++ map (a: "${a}.${cluster.domain}") (n.aliases or [ ])
        ++ lib.optional (n.role or "" == "head") name;
    in
    pad 16 (trim n.ip) + lib.concatStringsSep "  " names;

  ipmiHostLine = name:
    let
      n = checkedNodes.${name};
    in
    assert lib.assertMsg (n.ipmi or null != null)
      "registry: node ${name}: hosts renderer hit node without ipmi";
    pad 16 (trim n.ipmi.ip) + "${ipmiName name n}.${cluster.ipmiDomain}";

  # Nodes that carry IPMI entries, sorted by BMC name for stable output.
  ipmiNodeNames = lib.sort (a: b: lib.toLower (ipmiName a checkedNodes.${a})
    < lib.toLower (ipmiName b checkedNodes.${b}))
    (lib.filter (name: checkedNodes.${name}.ipmi or null != null) nodeNames);

  # ---- /etc/hosts block -----------------------------------------------------
  # ONE rendered hosts content, ONE channel (design decision, revised from
  # the earlier "option (a)" two-channel design): the marker-delimited block
  # in /etc/hosts serves BOTH consumers -- the head node's own resolver
  # (nsswitch reads /etc/hosts: zero-dependency, survives dnsmasq being
  # down) AND dnsmasq's cluster DNS (dnsmasq reads /etc/hosts by default and
  # re-reads it on SIGHUP; no `no-hosts` directive is set). Site entries
  # living outside the block (power strips, appliances, ...) remain cluster-
  # resolvable the same way. A separate addn-hosts file was tried and
  # dropped: pure duplication of the block. /etc/netboot-registry/ keeps
  # only what CANNOT ride in a hosts file: the DHCP reservations.

  hostsBody = ''
    ${lib.concatStringsSep "\n" (map nodeHostLine nodeNames)}

    # IPMI/BMC interfaces (${cluster.ipmiDomain})
    ${lib.concatStringsSep "\n" (map ipmiHostLine ipmiNodeNames)}
  '';

  hostsManaged = ''
    # BEGIN netboot-registry managed entries -- GENERATED CONTENT, DO NOT EDIT.
    # Regenerate from the node registry (nodes/*.nix in the cluster repo)
    # and redeploy with the registry apply script.
    ${hostsBody}
    # END netboot-registry managed entries
  '';

  # ---- /etc/exports block ---------------------------------------------------
  # Whole-tree export of the persistent root: ONE line per client spec,
  # independent of fleet size. Per-node exports would scale /etc/exports
  # with the cluster AND couple node boot-time mounts to deploy ordering;
  # whole-tree keeps the exports block constant (policy, not node data)
  # and lets any node mount its persistent dir as long as NFS is up. Client
  # subnet(s) and options are site policy, declared in the cluster data
  # (nfs.clients / nfs.options); a missing or empty declaration is a
  # build-time error, consistent with the placeholder-free rule.

  nfsClients = cluster.nfs.clients or
    (fail "cluster data is missing nfs.clients (list of client specs, e.g. [ \"10.0.0.0/24\" ])");
  nfsOptions = cluster.nfs.options or
    (fail "cluster data is missing nfs.options (export options string, e.g. \"rw,no_root_squash\")");
  nfsClients' =
    if nfsClients == [ ] || nfsClients == [ "" ]
    then fail "nfs.clients must list at least one non-empty client spec"
    else nfsClients;

  exportsLines = lib.concatStringsSep "\n"
    (map (client: "${cluster.persistentRoot} ${client}(${nfsOptions})")
      nfsClients');

  exportsManaged = ''
    # BEGIN netboot-registry managed exports -- GENERATED CONTENT, DO NOT EDIT.
    # Regenerate from the node registry (nodes/*.nix in the cluster repo)
    # and redeploy with the registry apply script.
    ${exportsLines}
    # END netboot-registry managed exports
  '';

  # ---- dnsmasq DHCP reservations -------------------------------------------
  # Replaces /etc/ethers + read-ethers for registry nodes. Installed as a
  # dhcp-hostsfile (one host per line, format = right-hand side of
  # dhcp-host=); dnsmasq re-reads it on SIGHUP. No hostnames here on
  # purpose: DHCP-derived DNS names would inherit the global `domain=`
  # setting (wrong domain for the mgt subnet); all names come from the
  # hosts-format files instead. read-ethers stays enabled for the
  # historical non-registry entries in /etc/ethers.

  dhcpHostLine = name:
    let
      n = checkedNodes.${name};
      ipmiLines = lib.optionals (n.ipmi or null != null) [
        "${normMac n.ipmi.mac},${trim n.ipmi.ip}"
      ];
    in
    lib.concatStringsSep "\n"
      ([ "${normMac n.mac},${trim n.ip}" ] ++ ipmiLines);

  dnsmasqDhcpHostsFile = ''
    # Registry-rendered DHCP reservations, installed as a dnsmasq
    # dhcp-hostsfile (at /etc/netboot-registry/dhcp-hosts -- never in
    # /etc/dnsmasq.d, which dnsmasq parses as config). GENERATED from
    # the node registry -- do not edit here;
    # redeploy with the registry apply script. dnsmasq re-reads this file
    # on SIGHUP.
    ${lib.concatStringsSep "\n" (map dhcpHostLine nodeNames)}
  '';

  # ---- dnsmasq static pointer file ------------------------------------------
  # The only config-directive file. Configuration is NOT re-read on SIGHUP
  # (unlike the file it points to), so this file should rarely change; the
  # apply script restarts dnsmasq whenever its CONTENT changes.

  dnsmasqConfFile = ''
    # Netboot registry drop-in: static pointers to the registry-rendered
    # files (which ARE re-read on SIGHUP). Generated by the registry
    # machinery; edit the cluster repo's node registry, not this file.
    #
    # Cluster DNS comes from the /etc/hosts managed block (dnsmasq reads
    # /etc/hosts by default and re-reads it on SIGHUP). The DHCP data file
    # lives in /etc/netboot-registry/, NOT here: dnsmasq's conf-dir loads
    # EVERY file in /etc/dnsmasq.d as a config file, and hosts-format data
    # is fatal as config ("bad option" at startup). Only genuine config
    # directives belong in the dnsmasq config directory.
    dhcp-hostsfile=/etc/netboot-registry/dhcp-hosts
    ${lib.optionalString (cluster ? nixos) ''
      # iPXE client identification: iPXE sends option 175 (its extensions
      # option -- a BIOS PXE ROM never does), so dhcp-match can tag it for
      # the SECOND DHCP request of a boot (the one iPXE itself makes).
      # NOTE (verified on a first boot): this dhcp-boot rule can be
      # SHADOWED on sites whose DHCP configuration tags every PXEClient
      # vendorclass (iPXE identifies as a PXEClient too) and assigns the
      # bootfile through that tag -- such a rule wins regardless of this
      # file's later position. The unattended boot therefore does NOT
      # rely on autoboot: the nixos menu's cmdline does
      # "dhcp && chain <dispatch URL>" itself. These rules stay correct
      # and dormant -- they become load-bearing for undionly/UEFI boot
      # stages, at which point a shadowing site needs a negated-tag
      # bootfile rule ("tag:!ipxe"; the shipped dnsmasq.conf documents
      # the pattern as "tag:!gpxe,undionly.kpxe").
      dhcp-match=set:ipxe,175
      dhcp-boot=net:ipxe,${cluster.nixos.httpBaseUrl}/dispatch.ipxe
    ''}
  '';

  # ---- persistent-storage manifest -----------------------------------------
  # One line per netboot node:  <mac> <name>
  # The apply script materializes:
  #   <persistentRoot>/by-mac/<mac>      real dir   (chassis-stable key)
  #   <persistentRoot>/<name> -> by-mac/<mac>   symlink (what nodes mount)
  # Head nodes are excluded (they are not netbooted and own their disks).

  persistentNodes = lib.filter (name: checkedNodes.${name}.role or "" != "head")
    nodeNames;

  persistentManifest = ''
    # persistent-root: ${cluster.persistentRoot}
    # Registry persistent-storage manifest: <primary-mac> <node-name>
    # Persistent dirs are MAC-keyed (the chassis-stable property: data
    # follows the machine), symlinks are
    # functional-name-keyed (what nodes mount over /persistent).
    ${lib.concatStringsSep "\n"
      (map (name: "${normMac checkedNodes.${name}.mac} ${name}") persistentNodes)}
  '';

  # ---- PXE boot artifacts ----------------------------------------------------
  # For each pxe profile in use, the machinery renders ONE shared TFTP menu
  # and a shared HTTP dispatcher; per-node identity lives in MAC-keyed iPXE
  # scripts (HTTP tree). The per-node TFTP entries are SYMLINKS (hexip ->
  # shared menu), created/removed by the apply script -- the hand-era tree
  # shape, restored: hexip entries point at named menu files, never at
  # per-node generated files. Only the iPXE scripts are per-node, and they
  # are keyed by MAC -- the same key as the persistent directories.
  #
  # The dispatcher resolves the boot NIC's MAC via iPXE's ${netX/mac}
  # built-in setting (note the escaped antiquotation below: Nix must not
  # interpolate it). Unknown MACs chain to a missing file and drop the
  # node at the iPXE prompt -- only nodes the registry steered here can
  # reach the dispatcher at all.
  #
  # Whole-file artifacts carry a "netboot-registry-managed" marker line
  # (AFTER #!ipxe for scripts -- iPXE sniffs the magic at file start):
  # apply.sh uses it to distinguish registry-generated files from
  # hand-era content. Registry-owned hexip SYMLINKS are identified by
  # their target (a marker-carrying menu file or a rendered menu).

  pxeMarker = "netboot-registry-managed";

  pxeProfiles = {
    nixos = ''
      UI menu.c32
      MENU TITLE ${cluster.nixos.menuTitle}
      TIMEOUT 50
      TOTALTIMEOUT 3000
      DEFAULT nixos
      INCLUDE ${cluster.nixos.rescueInclude}
      MENU SEPARATOR
      LABEL nixos
          MENU LABEL NixOS (netboot)
          KERNEL ipxe.lkrn
          # The lkrn cmdline IS an iPXE script (one command line). DHCP
          # must happen BEFORE any fetch, and && sequences on success
          # (learned on the first boot): a bare "chain http://..." fails
          # with Network unreachable (no IP yet), and the failure path is
          # a silent exit to the BIOS (looks like a hang, then falls
          # through to the next boot device).
          APPEND dhcp && chain ${cluster.nixos.httpBaseUrl}/dispatch.ipxe
    '';
    # extended as further boot profiles are integrated
  };

  pxeNodeNames = lib.filter (name: checkedNodes.${name}.pxe or null != null)
    nodeNames;

  assertPxeProfiles = map
    (name:
      assert lib.assertMsg
        (lib.hasAttr checkedNodes.${name}.pxe pxeProfiles)
        ("registry: node ${name}: unknown pxe profile " +
          "'${toString checkedNodes.${name}.pxe}' (known: " +
          "${lib.concatStringsSep ", " (lib.attrNames pxeProfiles)})");
      true)
    pxeNodeNames;

  # Shared menus: only profiles actually in use are rendered.
  pxeProfilesInUse = lib.unique
    (map (name: checkedNodes.${name}.pxe) pxeNodeNames);

  pxeMenuFiles = map (profile:
    { name = "pxelinux.cfg/${profile}";
      path = pkgs.writeText "pxelinux.cfg-${profile}"
        ("# ${pxeMarker} pxelinux config -- GENERATED CONTENT, DO NOT EDIT.\n" +
         pxeProfiles.${profile});
    }) pxeProfilesInUse;

  pxeDispatch = {
    name = "nixos-netboot/dispatch.ipxe";
    path = pkgs.writeText "nixos-netboot-dispatch.ipxe" ''
      #!ipxe
      # ${pxeMarker} iPXE dispatcher -- GENERATED CONTENT, DO NOT EDIT.
      # Chains the boot NIC's per-node script (MAC-keyed). Regenerate from
      # the node registry and redeploy with the registry apply script.
      chain ${cluster.nixos.httpBaseUrl}/by-mac/''${netX/mac}.ipxe
    '';
  };

  # Per-node iPXE scripts, MAC-keyed. The marker comment is AFTER the
  # #!ipxe magic line: iPXE detects scripts by the magic bytes at the
  # START of the file. The final `chain` uses the ABSOLUTE image URL:
  # a relative `chain netboot.ipxe` would resolve against the script's
  # OWN directory (by-mac/), not the HTTP root -- first-boot lesson
  # (Not found at by-mac/netboot.ipxe).
  pxeIpxeFiles = map (name:
    let
      mid = checkedNodes.${name}.machineId or null;
      # The chain URL carries the node's IMAGE PROFILE: the payload
      # tree is per-profile (<httpBaseUrl>/<profile>/netboot.ipxe) so
      # nodes with different driver/hardware profiles boot different
      # images from the same registry.
      prof = checkedNodes.${name}.imageProfile or "base";
    in
    { name = "nixos-netboot/by-mac/${normMac checkedNodes.${name}.mac}.ipxe";
      path = pkgs.writeText "nixos-netboot-by-mac-${normMac checkedNodes.${name}.mac}.ipxe" ''
        #!ipxe
        # ${pxeMarker} iPXE script -- GENERATED CONTENT, DO NOT EDIT.
        # Regenerate from the node registry (nodes/*.nix in the cluster
        # repo) and redeploy with the registry apply script.
        # systemd.hostname= (not bare hostname=) is honored by systemd
        # PID 1 in EARLY boot -- before units load, which is what lets
        # the image's %H mount unit expand to this node's persistent path.
        # It also puts the right name in the DHCP request, so dnsmasq
        # registers it in DNS.
        # systemd.machine_id= (when the node declares one) gives PID 1
        # a stable machine identity from the first instruction:
        # journald and any machine-id consumer see the same value every
        # boot, with no NFS dependency. The apply script records the
        # same value in the node's persistent dir as /persistent/etc/machine-id,
        # where the image's overlay worker bind-mounts it over
        # /etc/machine-id once /persistent is up.
        # nokaslr: KASLR's randomized decompression target clobbered the
        # ~500MB initrd in memory under BIOS+iPXE on the first boot
        # ("invalid magic at start of compressed archive" panic); with
        # nokaslr the kernel decompresses to its fixed address and boots.
        # systemd.debug_shell= (when the cluster declares one) gives
        # PID 1 an unauthenticated root shell on that tty from the
        # earliest userspace -- the rescue instrument for wedged boots.
        # The image's netboot-debug-shell-handoff unit releases it to
        # the ordinary getty once multi-user is reached.
        set cmdline ${cluster.nixos.console} nokaslr systemd.hostname=${name}${lib.optionalString (mid != null) " systemd.machine_id=${mid}"}${lib.optionalString ((cluster.nixos.debugShell or null) != null) " systemd.debug_shell=${cluster.nixos.debugShell}"}
        chain ${cluster.nixos.httpBaseUrl}/${prof}/netboot.ipxe
      '';
    }) pxeNodeNames;

  # ipxe.lkrn: the BIOS pxelinux->iPXE chainloader, from nixpkgs. Only
  # present when at least one node uses a pxe profile.
  ipxeLkrnFiles = lib.optionals (pxeNodeNames != [ ]) [
    { name = "ipxe.lkrn"; path = "${pkgs.ipxe}/ipxe.lkrn"; }
  ];

  # Registry-managed pxelinux.cfg/<hexip> SYMLINKS: <hexip> <target-menu>.
  # The apply script creates these links (replacing anything in the way)
  # and removes registry-owned links no longer listed here.
  pxeSymlinks = ''
    ${lib.concatStringsSep "\n"
      (map (name:
        "${hexip checkedNodes.${name}.ip} ${checkedNodes.${name}.pxe}")
        pxeNodeNames)}
  '';

  # Head-node layout facts the apply script needs (where the TFTP/HTTP
  # trees live). Parsed from the header lines, persistent-dirs style.
  # image-profiles lists the image profiles the pxe nodes actually use:
  # the image build produces one payload subdirectory per profile and
  # the apply script materializes one HTTP payload tree per profile.
  usedImageProfiles =
    lib.unique
      (map (name: checkedNodes.${name}.imageProfile or "base") pxeNodeNames);
  nixosPaths = ''
    # tftp-dir: ${cluster.nixos.tftpDir}
    # http-dir: ${cluster.nixos.httpDir}
    # payload-dir: ${cluster.nixos.payloadDir}
    # image-profiles: ${lib.concatStringsSep " " usedImageProfiles}
  '';

  # Machine-id manifest: "<primary-mac> <machine-id>" for nodes that
  # DECLARE a stable machine identity. The per-node iPXE script renders
  # it onto the cmdline (systemd.machine_id=, honored by PID 1 from the
  # first instruction); the apply script records the same value in the
  # node's persistent dir as /persistent/etc/machine-id, where the image's
  # overlay worker bind-mounts it over /etc/machine-id once /persistent
  # is up. Absent = no cmdline parameter and no persistent-dir record.
  machineIdsManifest = ''
    # machine-id: <primary-mac> <machine-id>
  '' + lib.concatStringsSep "\n"
    (map (name: "${normMac checkedNodes.${name}.mac} ${checkedNodes.${name}.machineId}")
      (lib.filter (name: checkedNodes.${name}.machineId or null != null) nodeNames));

  # Admin-users manifest: one name per line -- the cluster's local admin
  # accounts (cluster.adminUsers). The apply script extracts exactly these
  # entries from the head node's password store (its own /etc/shadow by
  # default) into the SHARED SHADOW
  # fragment (<persistentRoot>/by-shared/etc/shadow): ONE fleet-wide copy
  # of the password data, which each node's overlay worker merges over its
  # image shadow at boot. This manifest carries only NAMES -- hashes live
  # solely in the head node's cluster shadow and in the rendered fragment.
  adminUsersManifest = ''
    # Registry-rendered admin account names (cluster.adminUsers in the
    # cluster repo). GENERATED CONTENT, DO NOT EDIT; redeploy with the
    # registry apply script.
    ${lib.concatStringsSep "\n" (map (u: u.name) (cluster.adminUsers or [ ]))}
  '';

  # ---- per-node persistent data ----------------------------------------------
  # Per-node state that lives in the node's persistent DIRECTORY (MAC-keyed,
  # <persistentRoot>/by-mac/<mac>, mounted by the node at /persistent)
  # instead of the image: which local disks the node mounts, and its
  # private-fabric NetworkManager profiles. The image stays node-agnostic;
  # the persistent dir shadows the rootfs layout, so the image's boot
  # worker presents the content at the paths it already looks at (NM
  # keyfile bind, wants-dir mirror + netboot-persistent.target).
  #
  # disks entries:
  #   { label = "buf1"; }                    plain: the house mountbylabel
  #                                          pattern -- activate the image's
  #                                          shared /etc/systemd/system/
  #                                          <label>.mount (cluster
  #                                          diskLabels) via a wants symlink
  #   { label = "buf1"; ro = true; }         read-only view: activate the
  #                                          image's shared <label>ro.mount
  #                                          (/<label>ro; cluster.roViews)
  #   { label = "buf1"; mount = "/buf1ro";   special: custom mountpoint or
  #     options = [ "ro" ]; }                options beyond the catalog --
  #                                          the persistent dir carries the
  #                                          unit FILE and the wants
  #                                          symlink points through
  #                                          /persistent at it. Mount units
  #                                          create their mountpoint at
  #                                          start time (systemd
  #                                          mount_enter_mounting), so
  #                                          per-node mountpoints need no
  #                                          tmpfiles plumbing.
  #
  # fabrics entries: NM keyfiles for the private fabric (static address,
  # MAC-matched, never the default route).
  #
  # Design rules:
  #   * Plain entries REQUIRE their label in cluster.diskLabels: the image
  #     must own the unit they activate. A plain entry for an unknown label
  #     is a build-time error (a dangling wants symlink would fail the
  #     target at boot).
  #   * Special mountpoints must NOT collide with a fleet label's
  #     mountpoint: same-name units from two sources invite shadowing
  #     confusion ("/buf1ro" is fine; "/buf1" as a special entry is not).
  #   * Everything is validated here, placeholder-free like the rest of
  #     the registry.

  persistentDataNodes = lib.filter (name:
    let n = checkedNodes.${name}; in
    (n.disks or [ ]) != [ ] || (n.fabrics or [ ]) != [ ]
  ) (lib.filter (name: checkedNodes.${name}.role or "" != "head") nodeNames);

  checkPersistentFabric = name: f:
    let
      id = if f.id or null == null then "netboot-fabric" else trim (toString f.id);
      mac = normMac f.mac;
      clonedMac = if f.clonedMac or null == null then null else normMac f.clonedMac;
      addr = trim (toString f.address);
      mtu = f.mtu or null;
      ipv6 = if f.ipv6 or null == null then "disabled" else trim (toString f.ipv6);
    in
    assert lib.assertMsg (macOk mac)
      "registry: node ${name}: fabric entry needs a valid primary-MAC-format address ('${toString f.mac}')";
    assert lib.assertMsg (clonedMac == null || macOk clonedMac)
      "registry: node ${name}: fabric clonedMac '${toString f.clonedMac}' is not a valid MAC";
    assert lib.assertMsg (lib.strings.match "([0-9]{1,3}\\.){3}[0-9]{1,3}/[0-9]{1,2}" addr != null)
      "registry: node ${name}: fabric address '${addr}' must be CIDR (e.g. 10.10.10.3/24)";
    assert lib.assertMsg (mtu == null || lib.strings.match "[0-9]+" (toString mtu) != null)
      "registry: node ${name}: fabric mtu '${toString mtu}' must be an integer";
    assert lib.assertMsg (lib.strings.match "[A-Za-z0-9._-]+" id != null)
      "registry: node ${name}: fabric id '${id}' has invalid characters";
    assert lib.assertMsg (lib.elem ipv6 [ "disabled" "auto" "link-local" ])
      "registry: node ${name}: fabric ipv6 must be one of disabled/auto/link-local ('${ipv6}')";
    { inherit id addr mtu ipv6 clonedMac; mac = mac; };

  checkPersistentDisks = name:
    let
      n = checkedNodes.${name};
      diskLabels = cluster.diskLabels or [ ];
      roViews = cluster.roViews or [ ];
    in
    map (d:
      let
        label = trim (toString (d.label or ""));
        opts = map (o: trim (toString o)) (d.options or [ ]);
        roView = (d.ro or false) == true;
        mount = if d.mount or null == null then "/${label}" else trim (toString d.mount);
        # imageUnit = the entry activates a shared IMAGE unit (the plain
        # house pattern, or a fleet read-only view) -- wants symlink only,
        # no per-node file. Anything else renders a per-node unit file.
        plain = !roView && opts == [ ] && mount == "/${label}";
        imageUnit = roView || plain;
        unitName = if roView then "${label}ro.mount"
                   else lib.removePrefix "/" mount + ".mount";
      in
      assert lib.assertMsg (lib.strings.match "[A-Za-z0-9._-]+" label != null)
        "registry: node ${name}: disk label '${label}' is not a usable filesystem label";
      assert lib.assertMsg (lib.all (o: lib.strings.match "[A-Za-z0-9.,_+-]+" o != null) opts)
        "registry: node ${name}: disk options for '${label}' contain characters outside [A-Za-z0-9.,_+-]";
      assert lib.assertMsg (!(d.ro or false) || (d.mount or null == null && opts == [ ]))
        "registry: node ${name}: ro disk entry for '${label}' uses the fleet's read-only view; do not combine ro with mount/options";
      assert lib.assertMsg (lib.strings.match "/[A-Za-z0-9._-]+" mount != null)
        "registry: node ${name}: mountpoint '${mount}' for '${label}' must be a single simple path component (systemd unit-name escaping is not implemented)";
      # NB: implication direction -- only a RO entry requires the label in
      # roViews. (A first draft wrote !roView -> ..., which fires for every
      # plain entry whose label isn't a ro view.)
      assert lib.assertMsg (roView -> lib.elem label roViews)
        "registry: node ${name}: read-only disk entry '${label}' activates the image's shared <label>ro.mount, but '${label}' is not in cluster.roViews (add it there, or use mount/options to render a per-node file in the node's persistent dir)";
      assert lib.assertMsg (plain -> lib.elem label diskLabels)
        "registry: node ${name}: plain disk entry '${label}' activates the image's shared <label>.mount, but '${label}' is not in cluster.diskLabels (add it there, or give the entry explicit mount/options to render a per-node file in the node's persistent dir)";
      assert lib.assertMsg (!imageUnit ->
        (lib.all (l: mount != "/${l}") diskLabels) &&
        (lib.all (l: mount != "/${l}ro") roViews))
        "registry: node ${name}: special disk entry for '${label}' at ${mount} would collide with the image's mount unit of a fleet label or its read-only view";
      { inherit label mount opts imageUnit unitName; }
    ) (n.disks or [ ]);

  # Per-node bundle, validated: disks with unit names, fabrics normalized.
  # Also enforces uniqueness WITHIN a node (unit/link names and fabric ids
  # both land as filenames in the same persistent dir).
  persistentNodeData = name:
    let
      disks = checkPersistentDisks name;
      fabrics = map (f: checkPersistentFabric name f) (checkedNodes.${name}.fabrics or [ ]);
      linkNames = map (d: d.unitName) disks;
      fabIds = map (f: f.id) fabrics;
    in
    assert lib.assertMsg
      (lib.length (lib.unique linkNames) == lib.length linkNames)
      "registry: node ${name}: duplicate disk mount unit name(s): ${lib.concatStringsSep ", " linkNames}";
    assert lib.assertMsg
      (lib.length (lib.unique fabIds) == lib.length fabIds)
      "registry: node ${name}: duplicate fabric connection id(s): ${lib.concatStringsSep ", " fabIds}";
    {
      mac = normMac checkedNodes.${name}.mac;
      inherit name disks fabrics;
    };

  persistentData = map persistentNodeData persistentDataNodes;

  # Head nodes are not netbooted and get no persistent dir, so disks/fabrics
  # on one is site-data confusion. Checked over ALL nodes: the per-node
  # validation below only ever sees non-head nodes, so a check there would
  # be dead code.
  assertNoHeadPersistentData = map (name:
    let n = checkedNodes.${name}; in
    assert lib.assertMsg ((n.disks or [ ]) == [ ] || n.role or "" != "head")
      "registry: node ${name}: head nodes are not netbooted and get no persistent dir -- disks belong on netboot nodes";
    assert lib.assertMsg ((n.fabrics or [ ]) == [ ] || n.role or "" != "head")
      "registry: node ${name}: head nodes are not netbooted and get no persistent dir -- fabrics belong on netboot nodes";
    true
  ) nodeNames;

  # Global fabric-MAC uniqueness: a fabric NIC is as much an identity as a
  # primary NIC or BMC. (Empty until some node declares fabrics.)
  fabricMacs = map (f: f.mac) (lib.concatLists (map (n: n.fabrics) persistentData));

  # The wants-symlink manifest. apply.sh creates the wants directory in
  # EVERY non-head node's persistent dir (uniform pipeline: the worker
  # mirrors it and starts the target even when empty) and realizes one
  # symlink per line. Targets are node-side ABSOLUTE paths: plain entries
  # point at the image's shared mount units; special entries at unit files
  # the persistent dir itself carries, through the node's /persistent mount.
  persistentWantsLines = lib.concatLists (map (n:
    map (d:
      "${n.mac} ${n.name} ${d.unitName} " +
      (if d.imageUnit
       then "/etc/systemd/system/${d.unitName}"
       else "/persistent/etc/systemd/system/${d.unitName}"))
      n.disks
  ) persistentData);

  persistentWantsManifest = ''
    # persistent-wants: <primary-mac> <node-name> <linkname> <node-side-target>
    # Per-node activation of cluster feature units, installed by the apply
    # script into the node's persistent dir
    # (<persistentRoot>/by-mac/<mac>/etc/systemd/system/
    # netboot-persistent.target.wants/). The image's boot worker mirrors
    # this directory into /run/systemd/system/ and starts
    # netboot-persistent.target. GENERATED CONTENT, DO NOT EDIT;
    # redeploy with the registry apply script.
    ${lib.concatStringsSep "\n" persistentWantsLines}
  '';

  # Per-node persistent FILES: disk mount units beyond the fleet catalog
  # (plain and ro entries activate image units and need no file), and NM
  # fabric keyfiles. A cluster whose entries are all catalog activations
  # renders an empty persistent tree and apply.sh skips it.
  persistentFiles = lib.concatMap (n:
    (lib.concatMap (d:
      lib.optionals (!d.imageUnit) [{
        name = "persistent/${n.mac}/etc/systemd/system/${d.unitName}";
        path = pkgs.writeText "persistent-mount-${n.name}-${d.unitName}" ''
          # netboot-registry-managed mount unit -- GENERATED CONTENT, DO NOT EDIT.
          # Regenerate from the node registry and redeploy with the
          # registry apply script.
          [Unit]
          Description=${d.label} at ${d.mount} (${n.name})
          [Mount]
          What=/dev/disk/by-label/${d.label}
          Where=${d.mount}
          Options=noatime,nodiratime${lib.optionalString (d.opts != [ ]) ",${lib.concatStringsSep "," d.opts}"}
          TimeoutSec=10s
        '';
      }]) n.disks)
    ++ (map (f: {
        name = "persistent/${n.mac}/etc/NetworkManager/system-connections/${f.id}.nmconnection";
        path = pkgs.writeText "persistent-keyfile-${n.name}-${f.id}" ''
          # netboot-registry-managed NetworkManager keyfile -- GENERATED CONTENT, DO NOT EDIT.
          # Regenerate from the node registry and redeploy with the
          # registry apply script. Private fabric: static address, MAC
          # matched, never the default route.
          [connection]
          id=${f.id}
          type=ethernet

          [ethernet]
          mac-address=${f.mac}${lib.optionalString (f.mtu != null) "\nmtu=${toString f.mtu}"}${lib.optionalString (f.clonedMac != null) "\n# House-assigned MAC (the Ubuntu config's pre-up ifconfig hw ether\n# equivalent): NM sets it when the connection activates.\ncloned-mac-address=${f.clonedMac}"}

          [ipv4]
          method=manual
          address1=${f.addr}
          never-default=true

          [ipv6]
          method=${f.ipv6}
        '';
      }) n.fabrics)
  ) persistentData;

  # ---- artifacts ---------------------------------------------------------------

  artifacts = pkgs.linkFarm "registry-artifacts" (
    [
      { name = "etc-hosts.managed"; path = pkgs.writeText "etc-hosts.managed" hostsManaged; }
      { name = "dnsmasq-registry.conf"; path = pkgs.writeText "dnsmasq-registry.conf" dnsmasqConfFile; }
      { name = "dnsmasq-registry.dhcp-hosts"; path = pkgs.writeText "dnsmasq-registry.dhcp-hosts" dnsmasqDhcpHostsFile; }
      { name = "exports.managed"; path = pkgs.writeText "exports.managed" exportsManaged; }

      { name = "persistent-dirs"; path = pkgs.writeText "persistent-dirs" persistentManifest; }
      { name = "machine-ids"; path = pkgs.writeText "machine-ids" machineIdsManifest; }
      { name = "admin-users"; path = pkgs.writeText "admin-users" adminUsersManifest; }
      { name = "persistent-wants"; path = pkgs.writeText "persistent-wants" persistentWantsManifest; }
    ]
    ++ persistentFiles
    ++ lib.optionals (cluster ? nixos) [
      { name = "nixos-paths"; path = pkgs.writeText "nixos-paths" nixosPaths; }
    ]
    ++ lib.optionals (pxeNodeNames != [ ]) (
      [
        { name = "pxe-symlinks"; path = pkgs.writeText "pxe-symlinks" pxeSymlinks; }
      ]
      ++ pxeMenuFiles
      ++ [ pxeDispatch ]
      ++ pxeIpxeFiles
      ++ ipxeLkrnFiles
    )
  );

in
assert lib.all lib.id (assertUniqueness ++ assertPxeProfiles ++ assertNoHeadPersistentData);
artifacts
