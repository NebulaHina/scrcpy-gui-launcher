# -*- coding: utf-8 -*-
"""Build scrcpy-gui\\app-labels.json : {package_name: display label} for 3rd-party apps.

For each package we unzip just AndroidManifest.xml + resources.arsc on the device,
tar-gzip them, pull once, and resolve the <application android:label> string.
"""
import io
import json
import os
import subprocess
import sys
import tarfile
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from apk_label import app_label

ADB = r'C:\Users\NebulaHina\Tools\scrcpy-win64-v5.0.1\adb.exe'
SERIAL = '10AG4C1EUD0029T'
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'scrcpy-gui', 'app-labels.json')
TMP = tempfile.mkdtemp(prefix='applbl-')


def adb(*args, **kw):
    return subprocess.run([ADB, '-s', SERIAL] + list(args), capture_output=True,
                          text=True, encoding='utf-8', errors='replace', **kw)


def sh(cmd):
    return adb('shell', cmd)


def main():
    pkgs = []
    for line in sh('pm list packages -3').stdout.splitlines():
        line = line.strip()
        if line.startswith('package:'):
            pkgs.append(line[len('package:'):])
    pkgs = sorted(set(pkgs))
    print('packages:', len(pkgs), flush=True)

    labels = {}
    if os.path.exists(OUT):
        try:
            labels = json.load(io.open(OUT, encoding='utf-8'))
        except Exception:
            labels = {}

    for i, pkg in enumerate(pkgs, 1):
        if labels.get(pkg):
            continue
        path = sh('pm path ' + pkg).stdout
        apk = ''
        for l in path.splitlines():
            l = l.strip()
            if l.startswith('package:'):
                apk = l[len('package:'):]
                break
        if not apk:
            print('%3d %-45s no apk' % (i, pkg), flush=True)
            continue
        sh("rm -rf /data/local/tmp/lab && mkdir -p /data/local/tmp/lab && "
           "unzip -o -q '%s' resources.arsc AndroidManifest.xml -d /data/local/tmp/lab" % apk)
        sh('cd /data/local/tmp/lab && tar czf /data/local/tmp/lab.tgz resources.arsc AndroidManifest.xml')
        local = os.path.join(TMP, 'lab.tgz')
        adb('pull', '/data/local/tmp/lab.tgz', local)
        got = None
        if os.path.exists(local) and os.path.getsize(local) > 0:
            d = os.path.join(TMP, 'x')
            try:
                import shutil
                shutil.rmtree(d, ignore_errors=True)
                os.makedirs(d)
                with tarfile.open(local) as t:
                    t.extractall(d)
                got = app_label(d)
            except Exception:
                got = None
        if got:
            labels[pkg] = got.strip()
            print('%3d %-45s %s' % (i, pkg, labels[pkg]), flush=True)
        else:
            print('%3d %-45s ?' % (i, pkg), flush=True)
        io.open(OUT, 'w', encoding='utf-8').write(json.dumps(labels, ensure_ascii=False, indent=1, sort_keys=True))

    sh('rm -rf /data/local/tmp/lab /data/local/tmp/lab.tgz')
    print('saved', OUT, len(labels), flush=True)


if __name__ == '__main__':
    main()
