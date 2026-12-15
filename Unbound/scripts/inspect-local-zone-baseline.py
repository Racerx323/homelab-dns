#!/usr/bin/python3
"""Read-only paired-baseline input capture; no validation against an old zone."""
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import socket
import subprocess
import time

HOSTS = {'j1-svpihole0': ('10.1.0.53', 'fd36:5aa8:6971:1::53'),
         'j1-svpihole00': ('10.1.0.54', 'fd36:5aa8:6971:1::54')}
NAMES = ('ntpviz.local.theama.co.', 'webmin-j2-svpi3bmf.local.theama.co.')


def emit(kind, value):
    print(json.dumps({'kind':kind, 'epoch':time.time(), 'value':value}), flush=True)


def command(argv):
    try:
        result = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True,
                                timeout=12, env={'PATH':'/usr/sbin:/usr/bin:/sbin:/bin','LC_ALL':'C'})
    except subprocess.TimeoutExpired as error:
        emit('command', {'argv':argv,'status':None,'timeout':True,
                         'stdout':(error.stdout or b'')[:65536].decode(errors='replace'),
                         'stderr':(error.stderr or b'')[:65536].decode(errors='replace')})
        raise
    emit('command', {'argv':argv,'status':result.returncode,
                     'stdout':result.stdout[:65536].decode(errors='replace'),
                     'stderr':result.stderr[:65536].decode(errors='replace')})
    if result.returncode or len(result.stdout)>65536 or len(result.stderr)>65536:
        raise ValueError('read-only command failed or exceeded bound')


def queries(expected, names, paired):
    endpoints = [('127.0.0.1', '5335'), ('::1', '5335')]
    endpoints.extend((a, '53') for a in HOSTS[expected])
    records = [(name, kind) for name in names for kind in ('A', 'AAAA')]
    if paired:
        endpoints.extend((a, '53') for a in ('10.1.0.55', 'fd36:5aa8:6971:1::55'))
        records.extend((ipaddress.ip_address(a).reverse_pointer+'.', 'PTR')
                       for a in ('10.1.0.56', 'fd36:5aa8:6971:1::56'))
        records.append(('example.com.', 'A'))
    for address, port in endpoints:
        for name, kind in records:
            yield ['/usr/bin/dig', '-r', '@'+address, '-p', port, name, kind,
                   '+time=2', '+tries=1', '+ignore', '+nosearch', '+nocookie',
                   '+noall', '+comments', '+answer', '+authority']


def collect(helper, expected, names=NAMES, paired=False):
    before = Path('/proc/sys/kernel/random/boot_id').read_text().strip()
    actual = socket.gethostname().split('.')[0]
    emit('identity', {'hostname':actual,'boot_id':before})
    if os.geteuid()!=0 or expected not in HOSTS or actual!=expected:
        raise ValueError('root and declared host identity required')
    expanded, files, edges = helper.config_graph()
    raw, meta = helper.read_file(helper.FRAGMENT)
    emit('configuration', {'fragment':raw.decode(),'metadata':meta,
                          'expanded':expanded.decode(),'files':files,'edges':edges})
    binaries = ('/usr/sbin/unbound-checkconf', '/usr/bin/systemctl', '/usr/bin/dig', '/usr/local/bin/pihole')
    if paired:
        binaries += ('/usr/sbin/unbound', '/usr/bin/pihole-FTL')
    for name in binaries:
        # Native binaries may use platform symlinks; hash the resolved installed object.
        resolved=Path(name).resolve(strict=True)
        with resolved.open('rb') as stream:
            size=os.fstat(stream.fileno()).st_size
            digest=hashlib.file_digest(stream,'sha256').hexdigest()
        emit('binary', {'path':name,'resolved':str(resolved),'sha256':digest,'size':size})
    command(['/usr/sbin/unbound-checkconf','/etc/unbound/unbound.conf'])
    command(['/usr/sbin/ip','-j','address','show'])
    command(['/usr/bin/systemctl','show','unbound.service','pihole-FTL.service','keepalived.service','caddy.service',
             '--property=Id,LoadState,ActiveState,SubState,MainPID,InvocationID,Result'])
    if paired:
        services = ('unbound.service', 'pihole-FTL.service', 'keepalived.service', 'caddy.service')
        command(['/usr/sbin/unbound', '-V'])
        command(['/usr/bin/journalctl', '--no-pager', '-n', '0', '--show-cursor'])
        command(['/usr/bin/systemctl', 'show', *services,
                 '--property=Id,FragmentPath,DropInPaths,Restart,TimeoutStartUSec,TimeoutStopUSec'])
        try:
            versions = helper.read_file('/etc/pihole/versions')[0]
        except (OSError, ValueError) as error:
            emit('versions', {'unavailable': type(error).__name__})
        else:
            settings = helper.control_projection(versions)['selected_settings']
            emit('versions', [row['text'] for row in settings if row['text'].startswith(('CORE_VERSION=', 'FTL_VERSION='))])
    for argv in queries(expected, names, paired):
        command(argv)
    if paired:
        command(['/usr/sbin/ip', '-j', 'address', 'show'])
        command(['/usr/bin/systemctl', 'show', *services,
                 '--property=Id,LoadState,ActiveState,SubState,MainPID,InvocationID,Result'])
    final_expanded, final_files, final_edges = helper.config_graph()
    after=Path('/proc/sys/kernel/random/boot_id').read_text().strip()
    emit('continuity', {'boot_id':after,'config_same':(expanded,files,edges)==(final_expanded,final_files,final_edges)})
    if before!=after or (expanded,files,edges)!=(final_expanded,final_files,final_edges):
        raise ValueError('capture continuity changed')
    emit('complete', True)


def main():
    import argparse
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--directory', type=Path, required=True)
    parser.add_argument('--sha256', required=True)
    parser.add_argument('--node', choices=('dns53','dns54'), required=True)
    args=parser.parse_args()
    root=args.directory.absolute()
    import stat
    info=root.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid!=os.getuid() or stat.S_IMODE(info.st_mode)!=0o700:
        raise ValueError('private owned operation directory required')
    index=(root/'SHA256SUMS').read_bytes()
    if hashlib.sha256(index).hexdigest()!=args.sha256:
        raise ValueError('review digest mismatch')
    seen=set()
    for line in index.decode().splitlines():
        digest,name=line.split('  ',1)
        if Path(name).name!=name or name in seen or (root/name).is_symlink():
            raise ValueError('invalid bound file')
        if hashlib.sha256((root/name).read_bytes()).hexdigest()!=digest:
            raise ValueError('bound file changed')
        seen.add(name)
    if seen!={'worker.py','helper.py','targets.json','known_hosts','review.md'}:
        raise ValueError('closed review inputs required')
    if (root/'worker.py').read_bytes()!=Path(__file__).read_bytes():
        raise ValueError('frozen runner required')
    target=json.loads((root/'targets.json').read_bytes())[args.node]
    payload=("import types\n__name__='zone_capture'\n"+
             "scope={'__name__':'zone_helpers'}\nexec(compile("+repr((root/'helper.py').read_bytes())+",'helper.py','exec'),scope)\n"+
             "exec(compile("+repr((root/'worker.py').read_bytes())+",'worker.py','exec'))\n"+
             "collect(types.SimpleNamespace(**scope),"+repr(target['hostname'])+","+repr(target.get('names', NAMES))+","+repr(target.get('paired', False))+")\n").encode()
    options=['BatchMode=yes','StrictHostKeyChecking=yes','HostKeyAlgorithms=ssh-ed25519',
             'UpdateHostKeys=no','ProxyCommand=none','ProxyJump=none','ControlMaster=no',
             'ControlPath=none','ClearAllForwardings=yes','ForwardAgent=no','ForwardX11=no',
             'PermitLocalCommand=no','ConnectTimeout=8','GlobalKnownHostsFile=/dev/null',
             'UserKnownHostsFile='+str(root/'known_hosts'),'HostKeyAlias='+target['alias']]
    argv=['ssh','-F','/dev/null','-T','-4',*[item for option in options for item in ('-o',option)],
          target['ssh'],'cd / && sudo -n /usr/bin/python3 -I -B -']
    os.umask(0o077)
    with (root/(args.node+'-receipt.json')).open('x') as stream:
        json.dump({'sha256':args.sha256,'argv':argv,'started_epoch':time.time()},stream)
        stream.flush();os.fsync(stream.fileno())
    status=None
    try:
        with (root/(args.node+'.stdout')).open('xb') as stdout, (root/(args.node+'.stderr')).open('xb') as stderr:
            status=subprocess.run(argv,input=payload,stdout=stdout,stderr=stderr,timeout=240).returncode
    finally:
        with (root/(args.node+'-terminal.json')).open('x') as stream:
            json.dump({'returncode':status,'finished_epoch':time.time(),'uncertain':status is None},stream)
            stream.flush();os.fsync(stream.fileno())
    raise SystemExit(status)


if __name__=='__main__':
    main()
