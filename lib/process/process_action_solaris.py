#!/usr/bin/env python3
"""Fixed Solaris actions with child identity and durable, non-replaying journal."""
# Copyright 2026 ABLECLOUD. Apache-2.0.
import base64
import datetime as dt
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import select
import signal
import stat
import subprocess
import sys
import tempfile
import time
import uuid

ROOT=Path('/var/db/ablestack-process-actions')
class Rejected(Exception):
    pass

def compact(value):return json.dumps(value,ensure_ascii=False,allow_nan=False,separators=(',',':'),sort_keys=True)
def strict(raw):
    def pairs(items):
        result={}
        for key,value in items:
            if key in result:raise ValueError('duplicate key')
            result[key]=value
        return result
    return json.loads(raw,object_pairs_hook=pairs,parse_constant=lambda _:(_ for _ in ()).throw(ValueError('nonfinite')))
def stamp():return dt.datetime.now(dt.timezone.utc).isoformat(timespec='milliseconds').replace('+00:00','Z')
def canonical(value):
    if not isinstance(value,str) or str(uuid.UUID(value))!=value:raise ValueError('UUID')
def fields(value,names):
    if not isinstance(value,dict) or set(value)!=set(names.split()):raise ValueError('fields')
def validate(r):
    if r.get('schemaVersion') != '1.0':raise ValueError('version')
    fields(r['authority'],'vmUuid hostUuid placementGeneration')
    for value in (r['requestId'],r['authority']['vmUuid'],r['authority']['hostUuid']):canonical(value)
    gen=r['authority']['placementGeneration']
    if not isinstance(gen,str) or not re.fullmatch('[0-9]{1,20}',gen):raise ValueError('generation')
    if type(r['budgetMs']) is not int or not 1<=r['budgetMs']<=90000:raise ValueError('budget')
    if r['kind']=='readRequest':
        fields(r,'schemaVersion kind requestId authority operation operationId budgetMs')
        if r['operation']!='operation.get' or r['budgetMs']>10000:raise ValueError('operation')
        canonical(r['operationId'])
        return
    fields(r,'schemaVersion kind requestId authority operationId action identity snapshotId observedAt service budgetMs')
    if r['kind']!='actionRequest' or r['action'] not in ('process.terminate','process.kill','service.restart'):raise ValueError('action')
    canonical(r['operationId']);canonical(r['snapshotId']);fields(r['identity'],'vmUuid bootId pid startTicks')
    i=r['identity']
    if i['vmUuid']!=r['authority']['vmUuid'] or not isinstance(i['bootId'],str) or not i['bootId'].startswith('solaris:'):raise ValueError('identity')
    canonical(i['bootId'][len('solaris:'):])
    if type(i['pid']) is not int or not 1<=i['pid']<=4294967295 or not isinstance(i['startTicks'],str) or not re.fullmatch('[0-9]{1,20}',i['startTicks']):raise ValueError('PID identity')
    if not isinstance(r['observedAt'],str) or not r['observedAt'].endswith('Z'):raise ValueError('time')
    dt.datetime.fromisoformat(r['observedAt'].replace('Z','+00:00'))
    if r['action']=='service.restart':
        fields(r['service'],'manager name configurationHash');s=r['service']
        if s['manager']!='child' or not isinstance(s['name'],str) or s['name']!='ablestack-worker' or s['name'].startswith('-') or not re.fullmatch('[a-f0-9]{64}',s['configurationHash']):raise ValueError('service')
    elif r['service'] is not None or r['budgetMs']>15000:raise ValueError('action fields')
def failure(r,code):return dict(schemaVersion=r['schemaVersion'],kind='failure',requestId=r['requestId'],authority=r['authority'],error=dict(code=code,message='Process operation unavailable',retryMode='READ_ONLY' if code in ('BUSY','NOT_FOUND') else 'NONE'))
def result(r):
    value=dict(schemaVersion=r['schemaVersion'],kind='actionResult',requestId=r['requestId'],authority=r['authority'],operationId=r['operationId'],action=r['action'],identity=r['identity'],service=r['service'],state='ACCEPTED',effect='NOT_STARTED',submittedAt=stamp(),completedAt=None,guestExecPid=None,guestExitCode=None,postcondition='NOT_CHECKED',error=None)
    return value
def failed(value,code):
    value.update(state='FAILED',effect='NOT_STARTED',completedAt=stamp(),error=dict(code=code,message='Process action rejected',retryMode='NONE'));return value
def unknown(value):
    value.update(state='UNKNOWN',effect='MAY_HAVE_RUN',completedAt=None,postcondition='NOT_CHECKED',error=dict(code='RESULT_UNKNOWN',message='Execution may have occurred; query only',retryMode='READ_ONLY'));return value
def success(value):
    value.update(state='SUCCEEDED',effect='VERIFIED',completedAt=stamp(),guestExitCode=0,postcondition='SERVICE_RESTART_VERIFIED' if value['action']=='service.restart' else 'TARGET_EXITED',error=None);return value

def secure(path,directory=False):
    info=path.lstat()
    if (not stat.S_ISDIR(info.st_mode) if directory else not stat.S_ISREG(info.st_mode)) or info.st_uid!=0 or info.st_mode&0o077 or (not directory and info.st_nlink!=1):raise OSError('Unsafe journal path')
def save(path,value):
    data=compact(value).encode()
    if len(data)>16*1024*1024:raise OSError('Journal capacity')
    if path.exists() or path.is_symlink():secure(path)
    fd,name=tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd,'wb') as out:out.write(data);out.flush();os.fsync(out.fileno())
        os.replace(name,path)
        # SunOS 5.10 has O_NOFOLLOW but no O_DIRECTORY.
        parent = os.open(path.parent, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, 'O_DIRECTORY', 0))
        try:
            if not stat.S_ISDIR(os.fstat(parent).st_mode):
                raise NotADirectoryError(path.parent)
            os.fsync(parent)
        finally:
            os.close(parent)
    finally:
        if os.path.exists(name):os.unlink(name)

import pwd
import socket
import pwd
import struct


def psinfo(pid):
    # Solaris amd64 psinfo_t through pr_fname. Never read pr_psargs.
    with open('/proc/%d/psinfo' % pid, 'rb', buffering=0) as f:
        data = f.read(152)
    if len(data) != 152 or struct.unpack_from('<i', data, 8)[0] != pid:
        raise ProcessLookupError(pid)
    seconds, ns = struct.unpack_from('<qq', data, 88)
    return dict(pid=pid, ppid=struct.unpack_from('<i', data, 12)[0],
                euid=struct.unpack_from('<I', data, 28)[0],
                rss=struct.unpack_from('<Q', data, 56)[0] * 1024,
                ticks=str(seconds * 1000000 + ns // 1000),
                name=data[136:152].split(b'\0')[0].decode(errors='replace'),
                state='running' if struct.unpack_from('<i', data, 4)[0] else 'zombie')

CONFIG = Path('/usr/local/etc/ablestack-worker.json')
RUNTIME = Path('/var/run/ablestack-worker')
SOCK = str(RUNTIME / 'control')


def boot():
    return 'solaris:' + str(uuid.UUID(Path('/var/run/ablestack-boot-id').read_text().strip()))


def config():
    secure(CONFIG)
    data = CONFIG.read_bytes()
    spec = strict(data.decode())
    fields(spec, 'user argv')
    user = pwd.getpwnam(spec['user'])
    argv = spec['argv']
    if not user.pw_uid or not user.pw_gid or not isinstance(argv, list) or not argv:
        raise ValueError('Require an unprivileged foreground service')
    if not all(isinstance(a, str) and '\0' not in a for a in argv):
        raise ValueError('Invalid command')
    binary = Path(argv[0])
    if not binary.is_absolute() or binary.resolve() != binary or not binary.is_file():
        raise ValueError('Require absolute executable')
    for path in [binary, *binary.parents]:
        st = path.lstat()
        if st.st_uid or st.st_mode & 0o022:
            raise PermissionError('Untrusted executable')
    digest = hashlib.sha256(data)
    with binary.open('rb') as f:
        for block in iter(lambda: f.read(65536), b''):
            digest.update(block)
    service = dict(manager='child', name='ablestack-worker', configurationHash=digest.hexdigest())
    return user, argv, service


class Worker:
    def __init__(self):
        user, argv, self.service = config()
        # Only the single-threaded parent reaps this child. Until reaped
        # the kernel cannot reuse its PID, including during signal delivery.
        signal.signal(signal.SIGCHLD, signal.SIG_DFL)
        self.pid = os.fork()
        if self.pid == 0:
            try:
                os.closerange(3, 65536)
                os.umask(0o077)
                os.setgroups([])
                os.setgid(user.pw_gid)
                os.setuid(user.pw_uid)
                os.chdir('/')
                os.execve(argv[0], argv, {'PATH':'/bin:/usr/bin:/usr/local/bin','HOME':'/'})
            finally:
                os._exit(127)
        if self.exited(0.5):
            raise OSError('Worker exited at startup')
        if psinfo(self.pid)['euid'] != user.pw_uid:
            raise PermissionError('Unexpected worker owner')
        self.ticks = psinfo(self.pid)['ticks']
        self.boot = boot()

    def exited(self, seconds):
        until = time.monotonic() + seconds
        while self.pid:
            if os.waitpid(self.pid, os.WNOHANG)[0]:
                self.pid = 0
                return True
            if time.monotonic() >= until:
                return False
            time.sleep(.025)
        return True

    def dispatch(self, request):
        identity = dict(pid=self.pid, startTicks=self.ticks, bootId=self.boot)
        if request == {'query': True}:
            return dict(identity=identity, service=self.service, supervisor=os.getpid())
        try:
            current = config()[2]
        except (OSError, ValueError, KeyError):
            return 'STALE_IDENTITY'
        if request['identity'] != identity or current != self.service or boot() != self.boot:
            return 'STALE_IDENTITY'
        restart = request['action'] == 'service.restart'
        if request['service'] != (self.service if restart else None):
            return 'STALE_IDENTITY'
        sig = signal.SIGKILL if request['action']=='process.kill' else signal.SIGTERM
        if self.exited(0):
            return 'STALE_IDENTITY'
        previous = self.pid
        os.kill(self.pid, sig)
        if not self.exited(5):
            return 'UNKNOWN'
        if restart:
            self.__init__()
            if self.pid == previous or config()[2] != self.service:
                return 'UNKNOWN'
        return 'OK'


def supervise():
    os.umask(0o077)
    RUNTIME.mkdir(mode=0o700, exist_ok=True)
    secure(RUNTIME, True)
    with (RUNTIME/'lock').open('a') as lock, socket.socket(socket.AF_UNIX) as listener:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        Path(SOCK).unlink(missing_ok=True)
        listener.bind(SOCK)
        listener.listen(4)
        listener.settimeout(1)
        worker = Worker()
        while not worker.exited(0):
            try:
                client, _ = listener.accept()
            except (TimeoutError, socket.timeout):
                continue
            with client:
                client.settimeout(2)
                try:
                    raw = client.makefile('rb').readline(4096)
                    message = strict(raw.decode())
                    result = worker.dispatch(message)
                    client.sendall(compact(result).encode())
                    if result == 'OK' and message['action'] != 'service.restart':
                        return 0
                except (BrokenPipeError, ConnectionResetError, TimeoutError, socket.timeout):
                    continue
                except (ValueError, KeyError, OSError):
                    return 1
    return 0


def action(r, record, persist, deadline):
    i = r['identity']
    if i['bootId'] != boot() or not Path(SOCK).exists():
        raise Rejected('STALE_IDENTITY')
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(min(8, max(.01, deadline-time.monotonic())))
        client.connect(SOCK)
        ident = {k:i[k] for k in ('bootId','pid','startTicks')}
        data = dict(identity=ident, service=r['service'], action=r['action'])
        record['stage'] = 'dispatched'
        persist()
        client.sendall((compact(data)+'\n').encode())
        answer = strict(client.makefile('rb').read(512).decode())
        if answer == 'OK':
            success(record['result'])
        elif answer == 'STALE_IDENTITY':
            failed(record['result'], 'STALE_IDENTITY')
        else:
            unknown(record['result'])
        persist()


def reconcile(record, persist):
    value = record['result']
    if value['state'] in ('ACCEPTED','RUNNING'):
        unknown(value)
        persist()
    return value


def run(r,root=ROOT):
    validate(r)
    if os.geteuid()!=0:return failure(r,'PERMISSION_DENIED')
    root.mkdir(mode=0o700,parents=False,exist_ok=True);secure(root,True)
    lock=os.open(root/'lock',os.O_RDWR|os.O_CREAT|os.O_NOFOLLOW,0o600)
    try:
        secure(root/'lock');fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        journal=root/'journal.json'
        if journal.exists() or journal.is_symlink():
            secure(journal)
            if journal.stat().st_size>16*1024*1024:raise OSError('journal size')
            state=strict(journal.read_text())
        else:state={'vmUuid':r['authority']['vmUuid'],'generation':'0','records':{}}
        def persist():save(journal,state)
        if state['vmUuid']!=r['authority']['vmUuid'] or int(r['authority']['placementGeneration'])<int(state['generation']):return failure(r,'STALE_AUTHORITY')
        state['generation']=r['authority']['placementGeneration'];persist()
        records=state['records'];old=records.get(r['operationId'])
        if r['kind']=='readRequest':
            if old is None:return failure(r,'NOT_FOUND')
            return reconcile(old,persist)
        digest=hashlib.sha256(compact({k:r[k] for k in ('action','identity','service','snapshotId','observedAt')}).encode()).hexdigest()
        if old:
            if old['digest']!=digest or old['result']['requestId']!=r['requestId']:return failure(r,'REQUEST_CONFLICT')
            return reconcile(old,persist)
        if any(x['result']['requestId']==r['requestId'] for x in records.values()):return failure(r,'REQUEST_CONFLICT')
        if len(records)>=4096 or any(x['result']['state'] in ('ACCEPTED','RUNNING','UNKNOWN') for x in records.values()):return failure(r,'BUSY')
        # Snapshot freshness is checked by Cloud monotonic time and the host
        # reservation. Guest and host wall clocks are not a shared clock.
        record={'digest':digest,'stage':'reserved','result':result(r)};records[r['operationId']]=record;persist()
        try:action(r,record,persist,time.monotonic()+r['budgetMs']/1000)
        except (Rejected,OSError,ValueError,TimeoutError,subprocess.SubprocessError) as error:
            if record['stage']=='reserved':
                code=(str(error) if isinstance(error,Rejected) else
                      'PERMISSION_DENIED' if isinstance(error,PermissionError) else
                      'STALE_IDENTITY' if isinstance(error,(FileNotFoundError,ProcessLookupError)) else 'CHECK_FAILED')
                failed(record['result'],code)
            else:unknown(record['result'])
            persist()
        return record['result']
    except BlockingIOError:return failure(r,'BUSY')
    finally:os.close(lock)
def main():
    if len(sys.argv)!=3 or sys.argv[1]!='--request-base64':return 2
    raw=base64.b64decode(sys.argv[2],validate=True)
    if len(raw)>65536:return 2
    r=strict(raw.decode('utf-8'));validate(r)
    # Crash/timeout leaves durable intent. Never turn parent exit into a replay.
    signal.signal(signal.SIGALRM,lambda *_:os._exit(3));signal.setitimer(signal.ITIMER_REAL,r['budgetMs']/1000+1)
    try:print(compact(run(r)))
    finally:signal.setitimer(signal.ITIMER_REAL,0)
    return 0
if __name__=='__main__':
    if sys.argv[1:]==['--supervise']:sys.exit(supervise())
    try:sys.exit(main())
    except (ValueError,KeyError,TypeError,OSError):sys.exit(3)
