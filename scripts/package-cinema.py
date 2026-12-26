"""Stage the same offline cinema engine on both native platforms. No npm install."""
import os, hashlib, platform, shutil, subprocess, sys, tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[1]
dest = Path(sys.argv[1]) / 'Cinema'
arch = sys.argv[2]
mac = sys.platform == 'darwin'
if mac and arch != 'arm64':
    raise SystemExit("Cinema macOS packaging currently requires Apple Silicon")
dest.mkdir(parents=True, exist_ok=True)
for f in (root/'shared/cinema').iterdir():
    if f.suffix in ('.mjs','.lua','.json') and not f.name.endswith('.test.mjs'):
        shutil.copy2(f, dest/f.name)

def run(*args, **opts):
    subprocess.run([str(x) for x in args], check=True, **opts)

def download(url, target, sha):
    run('curl' if mac else 'curl.exe','-fsSL','--retry','6','--retry-delay','3','--retry-all-errors','--max-time','240',url,'-o',target)
    if sha and hashlib.sha256(target.read_bytes()).hexdigest() != sha:
        raise RuntimeError('Digest mismatch for '+target.name)

def bundled(name, target, sha):
    # Copy byte-for-byte on Windows too. All digests are from the originally pinned releases.
    source = root/'shared/cinema/vendor'/name
    if hashlib.sha256(source.read_bytes()).hexdigest() != sha:
        raise RuntimeError('Digest mismatch for '+name)
    shutil.copyfile(source, target)

version = 'v24.14.1'
base = f'https://nodejs.org/dist/{version}/'
name = f'node-{version}-' + ('darwin-arm64.tar.gz' if mac else f'win-{arch}.zip')
binary = 'node' if mac else 'node.exe'
players = {
 'mac': ('macos-15-arm','be1b8d2445e6880860869c080b8710dee189721f1fa4689840db6a2c10d7be69'),
 'x64': ('x86_64-w64-mingw32-full','c7d4ff6a67dd33659f71d81efa56335fea2213c7522fd67235f3abf0d9ea1dbd'),
 'arm64': ('aarch64-w64-mingw32-full','6ea73a506a9c4372b253494c84b1a58d7b2cd09bcd290e4521cddee1f74401c6')
}
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    download(base+'SHASUMS256.txt', tmp/'checksums', None)
    sha = next(line.split()[0] for line in (tmp/'checksums').read_text().splitlines() if line.endswith(' '+name))
    download(base+name, tmp/name, sha)
    prefix = name.removesuffix('.tar.gz').removesuffix('.zip')
    rel = 'bin/node' if mac else binary
    run('tar','-xf',tmp/name,'-C',tmp,prefix+'/'+rel,prefix+'/LICENSE')
    shutil.copy2(tmp/prefix/rel,dest/binary)
    shutil.copy2(tmp/prefix/'LICENSE',dest/'NODE-LICENSE')
    tools = {
        'mac': ('macarm64-gpl.tar.xz','d898cc819e7c4e9219d6410ddbdaada0838f14bec6ff89e283639915394cb43f'),
        'x64': ('win64-clang-gpl.zip','b65dd5011a80b5abec08bd559489cf188217238c8e38b5bf553504c974f5694d'),
        'arm64': ('winarm64-clang-gpl.zip','e1e0373cb989440590ce2d124f40988e3165ed338971ae14a97476cd61284785')
    }
    ext,sha = tools['mac' if mac else arch]
    download('https://github.com/jellyfin/jellyfin-ffmpeg/releases/download/v8.1.3-2/jellyfin-ffmpeg_8.1.3-2_portable_'+ext,tmp/ext,sha)
    ff = dest/'ffmpeg'
    ff.mkdir(exist_ok=True)
    unpack = tmp/'tools'
    unpack.mkdir()
    run('tar','-xf',tmp/ext,'-C',unpack)
    for f in unpack.rglob('*'):
        if f.is_file() and (f.stem in ('ffmpeg','ffprobe') or f.suffix in ('.dylib','.dll') or f.name.lower().startswith(('license','copying'))):
            shutil.copy2(f,ff/f.name)
            if mac and (f.suffix=='.dylib' or not f.suffix and f.stem in ('ffmpeg','ffprobe')):
                run('codesign','--force','--sign','-',ff/f.name)
    can_exec = (mac and platform.machine() == 'arm64') or (not mac and arch == 'x64')
    for tool in ('ffprobe','ffmpeg'):
        exe = ff/(tool if mac else tool+'.exe')
        if not exe.exists(): raise RuntimeError('Missing '+str(exe))
        if can_exec: run(exe,'-version',timeout=20)
    bundled('COPYING.GPLv3',ff/'GPLv3.txt',
             '8ceb4b9ee5adedde47b31e975c1d90c73ad27b6b165a1dcd80c7c545eb65b903')
    ui = dest/'ui'
    ui.mkdir(exist_ok=True)
    download('https://github.com/tomasklaen/uosc/releases/download/5.13.0/uosc.zip',tmp/'uosc.zip',
             '4be9da3289285300fa374496c3f1bfd7bb20ac08e890d25bd5a06b28eebe4882')
    run('tar','-xf',tmp/'uosc.zip','-C',ui)
    for asset in ('fonts/uosc_icons.otf','scripts/uosc/main.lua','scripts/uosc/intl/zh-hans.json'):
        if not (ui/asset).exists(): raise RuntimeError('Missing '+asset)
    bundled('LICENSE.LGPL',ui/'LGPLv2.1.txt',
             'dc626520dcd53a22f727af3ee42c770e56c97a64fe3adb063799d8ab032fe551')
    (ui/'script-opts').mkdir(exist_ok=True)
    shutil.copy2(root/'shared/cinema/uosc.conf',ui/'script-opts/uosc.conf')
    # po5/thumbfast @ 330d25ff55c749046051370a2afe5cd045e8f9fe
    bundled('thumbfast.lua',
             ui/'scripts/thumbfast.lua',
             'ff7ce48f324044af84d3e351bdba3b26507260d0057368e532175db142b99d99')
    bundled('LICENSE.thumbfast',
             ui/'MPL-2.0-thumbfast.txt',
             '3f3d9e0024b1921b067d6f7f88deb4a60cbe7a78e76c64e3f1d7fc3b779b9d04')
    shutil.copy2(root/'shared/cinema/thumbfast.conf',ui/'script-opts/thumbfast.conf')
    shutil.copy2(root/'THIRD_PARTY_NOTICES.md',dest)
    if can_exec:
        run(dest/binary, '--version')
        tests = list((root/'shared/cinema').glob('*.test.mjs'))
        if tests: run(dest/binary,'--test',*tests,env={**os.environ,'CINEMA_TEST_HOME':str(dest.resolve())})
    suffix,sha = players['mac' if mac else arch]
    download('https://github.com/mpv-player/mpv/releases/download/v0.42.0/mpv-v0.42.0-'+suffix+'.zip',tmp/'player.zip',sha)
    player = dest/'player'
    player.mkdir(exist_ok=True)
    if mac: run('ditto','-x','-k',tmp/'player.zip',player)
    else: run('tar','-xf',tmp/'player.zip','-C',player)
    if mac:
        for f in player.rglob('mpv.tar.gz'):
            run('tar','-xf',f,'-C',player)
            f.unlink()
        app = next(player.rglob('mpv.app'))
        run('codesign','--force','--deep','--sign','-',app)
        run('codesign','--force','--sign','-',dest/binary)
        exe = app/'Contents/MacOS/mpv'
    else:
        exe = next(player.rglob('mpv.exe'))
        # Some "full" archives also include the client DLL. Prefer the same pinned build.
        dll = next(player.rglob('libmpv-2.dll'), None)
        if not dll:
            lib_url, lib_sha = {
                'arm64': ('https://github.com/shinchiro/mpv-winbuild-cmake/releases/download/20261210/mpv-dev-aarch64-20261210-git-afd386480c.7z',
                          '2d6c2be4386b90a7f93340df0382272b16769849e1002a055a85dbc7a31786d9'),
                'x64': ('https://github.com/shinchiro/mpv-winbuild-cmake/releases/download/20261210/mpv-dev-x86_64-20261210-git-afd386480c.7z',
                          '9f7cb0c52e4e1297aa5ab2e33fe59273b81646a8d93b9361042d8d4c875d3af5'),
            }[arch]
            download(lib_url, tmp/'mpv-dev.7z', lib_sha)
            libdir = tmp/'mpv-dev'
            run('7z.exe','x','-y',tmp/'mpv-dev.7z','-o'+str(libdir))
            dll = next(libdir.rglob('libmpv-2.dll'))
            for notice in libdir.rglob('*'):
                if notice.is_file() and notice.name.lower().startswith(('copying','license')):
                    shutil.copy2(notice, dest/('libmpv-'+notice.name))
        target = dest.parent/'libmpv-2.dll'
        shutil.copy2(dll, target)
        run(sys.executable,root/'scripts/check-libmpv.py',target,arch,timeout=50)
        shutil.copy2(root/'engine-go/internal/api/workbench/LICENSE.react.txt',dest.parent/'LICENSE.react.txt')
    (dest/'player-path.txt').write_text(exe.relative_to(dest).as_posix(),encoding='utf-8')
    if can_exec:
        run(exe,'--no-config','--version',timeout=30)
    print("Verified Cinema runtime",binary,exe)
    if can_exec:
        server = root/'Vendor'/('openlist/openlist' if mac else 'openlist-win/openlist.exe')
        if server.exists():
            run(dest/binary,root/'scripts/verify-cinema.mjs',dest,server,timeout=90)
