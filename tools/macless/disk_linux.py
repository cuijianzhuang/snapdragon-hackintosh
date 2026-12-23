#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Helper of build-disk-linux.sh (Snapdragon-Hackintosh macless install): the parts of the Linux disk build that need Python.
Not meant to be run by hand.

    disk_linux.py names   --dvm DIR --inventory FILE
    disk_linux.py image   --dvm DIR --artifacts DIR --out DIR --size-gib N
    disk_linux.py stage   --dvm DIR --artifacts DIR --out DIR --repo DIR [--gpu-bundle DIR] [--absentd FILE]
                          --password-file FILE --user NAME [--ssh-key FILE] --ssh on|off --autologin on|off
    disk_linux.py finish  --dvm DIR --artifacts DIR --out DIR --trustcache FILE
    disk_linux.py verify  --dvm DIR --out DIR --user NAME

Adapted from mklikushin/xnulinux tools/cloud/vm/disk_linux.py (GPL-2.0-only, commit 299d08b) for the bare-metal
Yoga Slim 7x / YOGA Air 14s (83ED) layout of Snapdragon-Hackintosh. Differences from the xnulinux hosted layout:
- partition order is this project's: the main APFS container FIRST, then the 501 MiB iSC partition immediately
  after it (first 500 MiB iBootSystemContainer, last 1 MiB left blank for the XNU kernel log ring), matching
  docs/zh-CN/install.md section 3, so the two partitions can be dd'ed separately onto nvme0n1pA / nvme0n1pI;
- the iSC container holds exactly the three volumes Apple's installer makes (iSCPreboot, xART, Hardware);
- Data staging is this project's set (watchdogd disabled, WindowServer framebuffer-compression keys off,
  SoftwareUpdate off, optional x1e-absentd and a prebuilt GPU bundle), not the hosted tuning set: this machine
  has real Bluetooth/audio hardware, so those daemons are NOT disabled.

The APFS work is done by macOS-DroidVM's own scripts, loaded at run time from the checkout in --dvm (a pinned commit
that build-disk-linux.sh fetches; that repository has no licence file, so nothing of it is copied here), by
xnulinux's gui-user.py (fetched at a pinned commit, GPL-2.0-only) and by the Linux apfs driver.

Uses sudo for: insmod, losetup, mount, umount, mkapfs, and every write into a mounted volume. The password is read
from its file by a root process and never appears on a command line or in the output.
"""
import argparse
import importlib.util
import json
import os
import plistlib
import struct
import subprocess
import sys
import uuid
from pathlib import Path

MIB = 1 << 20
# This project's layout (install.md section 3): main APFS container first, then a 501 MiB iSC partition whose
# first 500 MiB hold the iBootSystemContainer and whose last 1 MiB is the kernel log ring (left blank here).
OFFSET = MIB                      # main APFS container starts at 1 MiB (GPT + alignment)
ISC_SIZE = 500 * MIB              # iBootSystemContainer inside the 501 MiB iSC partition
LOG_RING_SIZE = MIB
ISC_PARTITION_SIZE = ISC_SIZE + LOG_RING_SIZE
ISC_VOLUMES = [('iSCPreboot', 'B'), ('xART', 'X'), ('Hardware', 'H')]


def layout(size_gib):
    """Byte layout of mac.img for a main container of size_gib GiB. Pure function, unit-tested offline."""
    if not 32 <= size_gib <= 480:
        raise ValueError(f'size_gib {size_gib} outside 32..480')
    logical = size_gib << 30
    isc_offset = OFFSET + logical
    return {'apfs_offset': OFFSET, 'apfs_size': logical, 'isc_offset': isc_offset,
            'isc_container_size': ISC_SIZE, 'isc_partition_size': ISC_PARTITION_SIZE,
            'log_ring_offset': isc_offset + ISC_SIZE, 'log_ring_size': LOG_RING_SIZE,
            'image_size': isc_offset + ISC_PARTITION_SIZE + MIB}   # trailing MiB: backup GPT


def check_isc_volumes(names):
    """The three iSC volumes must fit the 500 MiB container; fail loudly instead of producing a short image."""
    want = [name for name, _ in ISC_VOLUMES]
    if sorted(names) != sorted(want):
        raise ValueError(f'iSC volumes {sorted(names)} != expected {sorted(want)} '
                         f'(they must fit the {ISC_SIZE // MIB} MiB iBootSystemContainer)')
ISC_TYPE = '69646961-6700-11AA-AA11-00306543ECAC'
APFS_TYPE = '7C3457EF-0000-11AA-AA11-00306543ECAC'
IDENTITY = 'vma2macosap'     # the virtual Mac of Apple's Virtualization framework: the identity the kernel collection is made from
COMPONENTS = ['StaticTrustCache', 'Cryptex1,SystemTrustCache', 'Cryptex1,AppTrustCache', 'Cryptex1,AppOS', 'Cryptex1,SystemOS', 'OS']
# never copied: APFS's transparent compression (the data arrives uncompressed) and the driver's own symlink attribute
XATTR_SKIP = ['osx.com.apple.decmpfs', 'osx.com.apple.ResourceFork', 'osx.com.apple.fs.symlink']
# install.md section 8: a fresh disk must have watchdogd disabled in launchd, or the boot panics after ~90 s
# ('watchdogd exited'); unixnu.toml's k27-deny-exec also redirects it to x1e-absentd. Unlike the xnulinux hosted
# list, bluetoothd/coreaudiod/etc. stay enabled: this machine has that hardware and native drivers for it.
DISABLE = ['com.apple.watchdogd']
# install.md section 8: framebuffer compression off (black screen with cursor only otherwise), in both plists.
WINDOWSERVER_KEYS = {'CAEnableFramebufferCompression': 0, 'CAEnableIOSurfaceCompression': 0,
                     'CAEnableDeepFramebuffer': 0}
# install.md section 8: never let macOS auto-update away from the build the trustcache/kernel were made for.
SOFTWAREUPDATE_KEYS = {'AutomaticDownload': 0, 'AutomaticallyInstallMacOSUpdates': 0,
                       'ConfigDataInstall': 0, 'CriticalUpdateInstall': 0}


def fail(message, code=1):
    print(f'disk_linux: {message}', file=sys.stderr)
    sys.exit(code)


def run(*command, **options):
    return subprocess.run([str(c) for c in command], check=True, **options)


def sudo(*command, **options):
    return run('sudo', '-n', *command, **options)


def sudo_ok(*command):
    return subprocess.run(['sudo', '-n', *map(str, command)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def root_read(path):
    return subprocess.run(['sudo', '-n', 'cat', str(path)], capture_output=True).stdout


def root_write(path, data, mode='644', owner='0:0'):
    subprocess.run(['sudo', '-n', 'tee', str(path)], input=data, stdout=subprocess.DEVNULL, check=True)
    sudo('chown', owner, path)
    sudo('chmod', mode, path)


def components(inventory):
    """{component: member file name} of the virtual-Mac identity in macOS-DroidVM's inventory of the restore image."""
    data = json.loads(Path(inventory).read_text())
    found = [i for i in data['identities'] if i['device_class'] == IDENTITY and i['variant'] == 'macOS Customer'
             and i['restore_behavior'] == 'Erase']
    if len(found) != 1:
        fail(f'{inventory}: {len(found)} identities for {IDENTITY}, one wanted')
    return {name: os.path.basename(found[0]['components'][name]['path']) for name in COMPONENTS}


def load_droidvm(dvm, artifacts, shim_dir):
    """macOS-DroidVM's make-macos-disk.py as a module, with the three changes described at the top of this file."""
    dvm = Path(dvm).resolve()
    # Two of its scripts import UniXNU's packed_ramdisk (the seed format of DroidVM's phone storage) when they load. Nothing
    # of it is used for a plain disk image, and UniXNU is not fetched, so an empty module stands in for it.
    stand_in = dvm / 'sources/UniXNU/drivers/DarwinBoot/Test'
    stand_in.mkdir(parents=True, exist_ok=True)
    if not (stand_in / 'packed_ramdisk.py').exists():
        (stand_in / 'packed_ramdisk.py').write_text('# stand-in written by xnulinux tools/cloud/vm/disk_linux.py: not used for a raw disk\n')
    if subprocess.run(['unshare', '-r', 'true'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
        shim_dir = Path(shim_dir)
        shim_dir.mkdir(parents=True, exist_ok=True)
        (shim_dir / 'unshare').write_text('#!/bin/sh\n# stand-in written by xnulinux tools/cloud/vm/disk_linux.py: this host forbids unprivileged user\n'
                                          '# namespaces, so `unshare -r mkapfs ... IMAGE` runs under sudo and IMAGE is handed back to the caller\n'
                                          '[ "$1" = -r ] && shift\nsudo -n "$@" || exit 1\nfor last; do :; done\n'
                                          'sudo -n chown "$(id -u):$(id -g)" "$last"\n')
        (shim_dir / 'unshare').chmod(0o755)
        os.environ['PATH'] = f"{shim_dir}:{os.environ['PATH']}"
    os.environ['MACOS_ARTIFACTS'] = str(Path(artifacts).resolve())
    os.chdir(dvm)
    sys.path.insert(0, str(dvm / 'scripts'))
    spec = importlib.util.spec_from_file_location('droidvm_make_macos_disk', dvm / 'scripts/make-macos-disk.py')
    mk = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mk)
    mk.OTHER_VOLUMES = [('Preboot', 'B'), ('VM', 'V'), ('Update', 'E')]
    original = mk.sudo

    def sudo_with_xattrs(*command, **options):
        command = [str(c) for c in command]
        if command and command[0] == 'rsync':
            command[1:1] = ['-X'] + [f'--filter=-x {name}' for name in XATTR_SKIP]
        return original(*command, **options)
    mk.sudo = sudo_with_xattrs
    return mk


def release(image, points):
    """Unmount what an interrupted run left behind and detach its loop devices."""
    for point in points:
        while subprocess.run(['mountpoint', '-q', str(point)]).returncode == 0:
            sudo('umount', point)
    listed = subprocess.run(['sudo', '-n', 'losetup', '-j', str(image), '-O', 'NAME', '--noheadings'], capture_output=True, text=True).stdout
    for loop in listed.split():
        sudo('losetup', '-d', loop)


def build_isc(mk, image, scratch, isc_offset):
    """The iBoot System Container (500 MiB at the head of the 501 MiB iSC partition; the last 1 MiB stays blank for the
    kernel log ring). mkapfs makes a container with one volume; macOS-DroidVM's apfs-add-volumes adds the other two
    (xART, Hardware). mkapfs allows one volume per 512 MiB; Apple's installer puts three in a 500 MB container, so
    the limit in the new container's superblock is raised to three, and the first volume gets the Preboot role."""
    volumes = mk.volumes
    isc = scratch / 'isc.img'
    isc.unlink(missing_ok=True)
    with open(isc, 'wb') as handle:
        handle.truncate(ISC_SIZE)
    run('unshare', '-r', volumes.MKAPFS, '-L', 'iSCPreboot', '-u', str(uuid.uuid4()).upper(), isc, stdout=subprocess.DEVNULL)
    img = mk.grow.Image(isc)
    checkpoint = mk.grow.Checkpoint(img)
    struct.pack_into('<I', checkpoint.sb, volumes.NX_MAX_FS, len(ISC_VOLUMES))
    checkpoint.put_superblock(img)
    (_, _, block, apsb), = volumes.Container(img).volumes()
    struct.pack_into('<H', apsb, volumes.APSB_ROLE, volumes.ROLES['B'])
    img.put(block, apsb)
    volumes.add_volumes(img, [(name, volumes.ROLES[role], False, str(uuid.uuid4()).upper())
                              for name, role in ISC_VOLUMES[1:]])
    img.map.close()
    img.handle.close()
    run('dd', f'if={isc}', f'of={image}', 'bs=1M', f'seek={isc_offset}', 'oflag=seek_bytes', 'conv=notrunc,sparse', 'status=none')
    isc.unlink()


def roles_of(mk, image):
    logical = image.stat().st_size - OFFSET - ISC_PARTITION_SIZE - MIB
    return mk.volumes.role_volumes(mk.grow.Image(image, OFFSET, logical)), logical


def isc_offset_of(image):
    return image.stat().st_size - ISC_PARTITION_SIZE - MIB


def attach(mk, image, logical):
    if subprocess.run(['grep', '-q', '^apfs ', '/proc/modules']).returncode:
        sudo('insmod', mk.APFS_KO)
    return subprocess.check_output(['sudo', '-n', 'losetup', '--find', '--show', '--offset', str(OFFSET), '--sizelimit', str(logical),
                                    str(image)], text=True).strip()


def cmd_names(args):
    for name, member in components(args.inventory).items():
        print(f'{name}\t{member}')


def cmd_image(args):
    out = Path(args.out).resolve()
    image, scratch = out / 'mac.img', out / 'scratch'
    scratch.mkdir(parents=True, exist_ok=True)
    release(image, [scratch / 'volume', scratch / 'source'])
    mk = load_droidvm(args.dvm, args.artifacts, out / 'shim')
    lay = layout(args.size_gib)
    logical, isc_offset = lay['apfs_size'], lay['isc_offset']
    image.unlink(missing_ok=True)
    with open(image, 'xb') as handle:
        handle.truncate(lay['image_size'])
    run('sgdisk', '-a', '8',
        '-n', f'1:{OFFSET // 512}:{(OFFSET + logical) // 512 - 1}', '-t', f'1:{APFS_TYPE}', '-c', '1:macOS',
        '-n', f'2:{isc_offset // 512}:{(isc_offset + ISC_PARTITION_SIZE) // 512 - 1}', '-t', f'2:{ISC_TYPE}', '-c', '2:iSC',
        image, stdout=subprocess.DEVNULL)
    build_isc(mk, image, scratch, isc_offset)
    roles = mk.build_container(image, OFFSET, logical, str(uuid.uuid4()).upper())
    print('volumes:', {mk.volumes.ROLE_NAMES.get(r, hex(r)): v for r, v in roles.items()}, flush=True)
    loop = attach(mk, image, logical)
    try:
        mk.fill(loop, roles, scratch)
    finally:
        sudo('losetup', '-d', loop)
    print('image: built')


def cmd_stage(args):
    out = Path(args.out).resolve()
    image, scratch = out / 'mac.img', out / 'scratch'
    scratch.mkdir(parents=True, exist_ok=True)
    point, source_point = scratch / 'volume', scratch / 'source'
    release(image, [point, source_point])
    mk = load_droidvm(args.dvm, args.artifacts, out / 'shim')
    volumes = mk.volumes
    roles, logical = roles_of(mk, image)
    repo, user = Path(args.repo).resolve(), args.user
    bundle = Path(args.gpu_bundle).resolve() if args.gpu_bundle else None
    point.mkdir(exist_ok=True)
    source_point.mkdir(exist_ok=True)
    loop = attach(mk, image, logical)
    source_loop = subprocess.check_output(['sudo', '-n', 'losetup', '--find', '--show', '--read-only', str(mk.ARTIFACTS / 'os.raw')],
                                          text=True).strip()
    mounted = []
    try:
        # the user template and the system's version come from Apple's untouched System volume (os.raw), mounted read-only:
        # two volumes of one container mounted together crashed the Linux driver for macOS-DroidVM's authors
        sudo('mount', '-t', 'apfs', '-o', 'ro', source_loop, source_point)
        mounted.append(source_point)
        sudo('mount', '-t', 'apfs', '-o', f'readwrite,vol={roles[volumes.ROLES["D"]][0]}', loop, point)
        mounted.append(point)
        D = point
        (mk.ARTIFACTS / 'SystemVersion.plist').write_bytes(root_read(source_point / 'System/Library/CoreServices/SystemVersion.plist'))
        # 1. the user: this repository's own script. The password file is read inside the root process.
        runner = ('import sys, runpy\nargv = sys.argv[1:]\nwith open(argv[4]) as f: pw = f.readline().rstrip("\\n")\n'
                  'if not pw: sys.exit("the password file is empty")\n'
                  'sys.argv = ["gui-user.py", argv[1], argv[2], argv[3], pw, "501"]\nrunpy.run_path(argv[0], run_name="__main__")\n')
        sudo('python3', '-c', runner, repo / 'tools/hosted/gui-user.py',  # fetched xnulinux checkout (GPL-2.0-only) D, source_point / 'System/Library/User Template', user,
             Path(args.password_file).resolve())
        home = D / 'Users' / user
        lw_path = D / 'Library/Preferences/com.apple.loginwindow.plist'
        if args.autologin == 'off':
            sudo('rm', '-f', D / 'private/etc/kcpassword')
            lw = plistlib.loads(root_read(lw_path))
            lw.pop('autoLoginUser', None)
            lw.pop('autoLoginUserUID', None)
            root_write(lw_path, plistlib.dumps(lw, fmt=plistlib.FMT_BINARY))
        # 2. this project's Data-volume set (install.md section 8). The GPU bundle is optional here: without it the
        # first boot uses the safe CPU-rendering entry and the bundle can be installed later; with it, it must be a
        # prebuilt NativeAdrenoMetalV2.bundle (building it still needs a Mac, see docs/zh-CN/macless-install.md).
        sudo('mkdir', '-p', D / 'Library/GPUBundles', D / 'Library/LaunchDaemons', D / 'Library/LaunchAgents',
             D / 'private/var/db/com.apple.xpc.launchd', D / 'Library/Preferences', D / 'private/etc',
             D / 'usr/local/libexec')
        # a fresh assembled disk has no installer keybag; clear any template leftovers so first boot makes its own
        sudo('sh', '-c', f'rm -f "{D}/private/var/keybags/"* 2>/dev/null; true')
        if bundle:
            sudo('rm', '-rf', D / 'Library/GPUBundles' / bundle.name)
            sudo('cp', '-R', bundle, D / 'Library/GPUBundles' / bundle.name)
            if bundle.name == 'NativeAdrenoMetalV2.bundle':
                # install-native-metal.sh drops this publish marker next to the bundle
                root_write(D / 'Library/GPUBundles/NativeAdrenoMetal.publish', b'')
            sudo('chown', '-R', '0:0', D / 'Library/GPUBundles')
            sudo('chmod', '-R', 'go-w,a+rX', D / 'Library/GPUBundles')
        # 3. x1e-absentd (optional prebuilt, signed binary; build.sh needs macOS codesign, so it cannot be made here)
        if args.absentd:
            sudo('cp', Path(args.absentd).resolve(), D / 'usr/local/libexec/x1e-absentd')
            sudo('chown', '0:0', D / 'usr/local/libexec/x1e-absentd')
            sudo('chmod', '755', D / 'usr/local/libexec/x1e-absentd')
        # the Data template's relative links (Applications/Safari.app -> ../System/Cryptexes/App/...) climb to the Data volume's
        # own root, which has no System/Cryptexes: point it at the real one
        if not sudo_ok('test', '-L', D / 'System/Cryptexes'):
            sudo('mkdir', '-p', D / 'System')
            sudo('ln', '-s', '/System/Cryptexes', D / 'System/Cryptexes')
        # 4. launchd's disabled list: watchdogd off (section 8), ssh per option; nothing else is forced
        path = D / 'private/var/db/com.apple.xpc.launchd/disabled.plist'
        old = root_read(path)
        disabled = plistlib.loads(old) if old else {}
        disabled.update({label: True for label in DISABLE})
        disabled['com.openssh.sshd'] = args.ssh != 'on'
        root_write(path, plistlib.dumps(disabled))
        user_disabled = {}
        # 5. WindowServer compression keys + SoftwareUpdate off (section 8), merged into any existing plists
        for rel, keys in [('Library/Preferences/com.apple.windowserver.plist', WINDOWSERVER_KEYS),
                          ('Library/Preferences/.GlobalPreferences.plist', WINDOWSERVER_KEYS),
                          ('Library/Preferences/com.apple.SoftwareUpdate.plist', SOFTWAREUPDATE_KEYS)]:
            path = D / rel
            old = root_read(path)
            value = plistlib.loads(old) if old else {}
            value.update(keys)
            root_write(path, plistlib.dumps(value, fmt=plistlib.FMT_BINARY))
        # 6. the ssh key
        if args.ssh_key:
            sudo('mkdir', '-p', home / '.ssh')
            sudo('cp', Path(args.ssh_key).resolve(), home / '.ssh/authorized_keys')
            sudo('chown', '-R', '501:20', home / '.ssh')
            sudo('chmod', '700', home / '.ssh')
            sudo('chmod', '600', home / '.ssh/authorized_keys')
        run('sync')
        listing = subprocess.check_output(['sudo', '-n', 'ls', str(D / 'Users'),
                                           str(D / 'private/var/db/dslocal/nodes/Default/users')], text=True)
        if f'{user}.plist' not in listing:
            fail('the user record is missing on the Data volume after staging')
        if bundle and not sudo_ok('test', '-d', D / 'Library/GPUBundles' / bundle.name):
            fail('the GPU bundle is missing on the Data volume after staging')
        if args.absentd and not sudo_ok('test', '-x', D / 'usr/local/libexec/x1e-absentd'):
            fail('x1e-absentd is missing on the Data volume after staging')
        print(f'stage: user {user}, automatic login {args.autologin}, ssh {args.ssh}, '
              f'gpu bundle {bundle.name if bundle else "none"}, absentd {"yes" if args.absentd else "no"}, '
              f'{sum(1 for v in disabled.values() if v)} system services disabled')
    finally:
        for mount in reversed(mounted):
            sudo('umount', mount)
        sudo('losetup', '-d', source_loop)
        sudo('losetup', '-d', loop)


def trustcache_payload(im4p):
    """The payload of an IM4P file: SEQUENCE { IA5 'IM4P', IA5 type, IA5 version, OCTET STRING payload, ... }."""
    def tlv(at):
        tag, n = im4p[at], im4p[at + 1]
        at += 2
        if n & 0x80:
            k = n & 0x7f
            n = int.from_bytes(im4p[at:at + k], 'big')
            at += k
        return tag, at, n
    _, at, n = tlv(0)
    end, items = at + n, []
    while at < end:
        tag, start, n = tlv(at)
        items.append((tag, im4p[start:start + n]))
        at = start + n
    if len(items) < 4 or items[0][1] != b'IM4P' or items[1][1] != b'trst' or items[3][0] != 4:
        fail('the static trust cache member is not a trust cache IM4P')
    return items[3][1]


def cmd_finish(args):
    out = Path(args.out).resolve()
    image, scratch = out / 'mac.img', out / 'scratch'
    release(image, [scratch / 'volume', scratch / 'source'])
    mk = load_droidvm(args.dvm, args.artifacts, out / 'shim')
    volumes = mk.volumes
    roles, _ = roles_of(mk, image)
    need = {'S': 'System', 'D': 'Data', 'B': 'Preboot', 'V': 'VM', 'E': 'Update'}
    missing = [name for letter, name in need.items() if volumes.ROLES[letter] not in roles]
    if missing:
        fail(f'the main container has no {", ".join(missing)} volume')
    isc = volumes.role_volumes(mk.grow.Image(image, isc_offset_of(image), ISC_SIZE))
    try:
        check_isc_volumes([volumes.ROLE_NAMES.get(r, hex(r)) for r in isc])
    except ValueError as error:
        fail(str(error))
    if volumes.ROLES['X'] not in isc:
        fail('the iBoot System Container has no xART volume')
    # ROOT_UUID: the System volume's. BOOT_UUID: its volume group's, which is the Data volume's UUID (as diskutil gives it).
    version = plistlib.loads((Path(args.artifacts) / 'SystemVersion.plist').read_bytes())
    (out / 'mac.conf').write_text(f'ROOT_UUID={roles[volumes.ROLES["S"]][1]}\nBOOT_UUID={roles[volumes.ROLES["D"]][1]}\n'
                                  f'MACOS={version["ProductVersion"]}\n')
    (out / 'trustcache.bin').write_bytes(trustcache_payload(Path(args.trustcache).read_bytes()))
    print((out / 'mac.conf').read_text(), end='')
    print(f'finish: {version["ProductName"]} {version["ProductVersion"]} ({version["ProductBuildVersion"]}), '
          f'trust cache {(out / "trustcache.bin").stat().st_size} bytes')


def cmd_verify(args):
    """Mount each written volume read-only, one at a time, and look for what a boot needs."""
    out = Path(args.out).resolve()
    image, scratch = out / 'mac.img', out / 'scratch'
    point = scratch / 'volume'
    release(image, [point, scratch / 'source'])
    mk = load_droidvm(args.dvm, args.artifacts, out / 'shim')
    volumes = mk.volumes
    roles, logical = roles_of(mk, image)
    point.mkdir(parents=True, exist_ok=True)
    wanted = {
        'S': ['System/Library/CoreServices/SystemVersion.plist', 'System/Library/dyld/dyld_shared_cache_arm64e', 'sbin/launchd',
              'usr/lib/libLaunchServicesSupport.dylib'],
        'B': ['Cryptexes/App/System/Applications/Safari.app'],
        'D': [f'Users/{args.user}/Library/Preferences/com.apple.SetupAssistant.plist',
              f'private/var/db/dslocal/nodes/Default/users/{args.user}.plist', 'private/var/db/.AppleSetupDone',
              'private/var/db/com.apple.xpc.launchd/disabled.plist',
              'Library/Preferences/com.apple.windowserver.plist',
              'Library/Preferences/com.apple.SoftwareUpdate.plist'],
    }
    bad = 0
    loop = attach(mk, image, logical)
    try:
        for letter, paths in wanted.items():
            sudo('mount', '-t', 'apfs', '-o', f'ro,vol={roles[volumes.ROLES[letter]][0]}', loop, point)
            try:
                for path in paths:
                    if sudo_ok('test', '-e', point / path):
                        print(f'ok      {letter}: {path}')
                    else:
                        print(f'MISSING {letter}: {path}')
                        bad = 1
                if letter == 'D':
                    marks = subprocess.run(['sudo', '-n', 'python3', '-c',
                                            'import os,sys\nprint(sum(1 for d,ds,fs in os.walk(sys.argv[1]) for e in ds if '
                                            '"osx.com.apple.rootless" in os.listxattr(os.path.join(d,e), follow_symlinks=False)))',
                                            str(point)], capture_output=True, text=True).stdout.strip()
                    print(f'info    D: {marks} directories carry the com.apple.rootless attribute')
            finally:
                sudo('umount', point)
    finally:
        sudo('losetup', '-d', loop)
    sys.exit(bad)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest='command', required=True)
    for name in ('names', 'image', 'stage', 'finish', 'verify'):
        p = sub.add_parser(name)
        p.add_argument('--dvm')
        p.add_argument('--artifacts')
        p.add_argument('--out')
        p.add_argument('--inventory')
        p.add_argument('--size-gib', type=int)
        p.add_argument('--repo')
        p.add_argument('--gpu-bundle')
        p.add_argument('--absentd')
        p.add_argument('--password-file')
        p.add_argument('--user', default='xnu')
        p.add_argument('--ssh-key')
        p.add_argument('--trustcache')
        for flag in ('--ssh', '--autologin'):
            p.add_argument(flag, choices=['on', 'off'], default='off')
    args = parser.parse_args()
    try:
        {'names': cmd_names, 'image': cmd_image, 'stage': cmd_stage, 'finish': cmd_finish, 'verify': cmd_verify}[args.command](args)
    except subprocess.CalledProcessError as error:
        fail(f'command failed with status {error.returncode}: {" ".join(map(str, error.cmd))[:300]}')


if __name__ == '__main__':
    main()
