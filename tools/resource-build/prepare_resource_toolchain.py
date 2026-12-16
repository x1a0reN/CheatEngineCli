"""从固定 FPC 3.2.2 源码构建私有链接器；原工具链保持只读。"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import urllib.request

SOURCE_URL = 'https://downloads.freepascal.org/fpc/dist/3.2.2/source/fpc-3.2.2.source.tar.gz'
SOURCE_SHA256 = 'd542e349de246843d4f164829953d1f5b864126c5b62fd17c9b45b33e23d2f44'
ROOT = Path(__file__).resolve().parent


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def prepare(toolchain, work):
    toolbin = toolchain/'Lazarus/fpc/3.2.2/bin/x86_64-win64'
    bootstrap = toolbin/'ppcx64.exe'
    bootstrap_date = subprocess.check_output([str(bootstrap), '-iD'], text=True).strip()
    if not re.fullmatch(r'\d{4}/\d{2}/\d{2}', bootstrap_date):
        raise ValueError('[resource-toolchain] unexpected bootstrap compiler date')
    bindir = work/'resource-toolchain'
    bindir.mkdir(parents=True, exist_ok=True)
    inputs = {name: sha(ROOT/name) for name in ('prepare_resource_toolchain.py', 'resource_object.py', 'ResourceCompiler.pas')}
    inputs.update(bootstrap=sha(bootstrap), bootstrap_date=bootstrap_date, configuration=sha(toolbin/'fpc.cfg'), python=sys.executable,
                  source_url=SOURCE_URL, source_sha256=SOURCE_SHA256)
    manifest_path = bindir/'toolchain.json'
    if manifest_path.exists():
        manifest = json.loads(manifest_path.read_text(encoding='utf-8'))
        if manifest['inputs'] == inputs and all((bindir/name).exists() and sha(bindir/name) == value for name, value in manifest['outputs'].items()):
            print('[resource-toolchain] verified existing private compiler')
            return
    archive = work/'fpc-3.2.2.source.tar.gz'
    if not archive.exists():
        print('[resource-toolchain] downloading pinned FPC 3.2.2 source', flush=True)
        urllib.request.urlretrieve(SOURCE_URL, archive)
    if sha(archive) != SOURCE_SHA256:
        raise ValueError(f'[resource-toolchain] source archive SHA256 mismatch: {archive}')
    with tarfile.open(archive) as tar:
        members = [member for member in tar.getmembers() if member.name.startswith('fpc-3.2.2/compiler/')
                   or member.name in ('fpc-3.2.2/COPYING', 'fpc-3.2.2/README')]
        tar.extractall(work, members=members, filter='data')
    compiler = work/'fpc-3.2.2/compiler'
    source = compiler/'ogcoff.pas'
    text = source.read_text(encoding='utf-8')
    original = '              peoptheader.DataDirectory[idx].size:=exesec.Size;'
    if text.count(original) != 1:
        raise ValueError('[resource-toolchain] unexpected ogcoff.pas UpdateDataDir source')
    # 资源 COFF 已包含空白前缀。只把最终 PE 资源目录指向其真实根，其他头字段沿原链接器生成。
    patched = original + """
              if (idx=PE_DATADIR_RSRC) and
                 (GetEnvironmentVariable('CECLI_RSRC_ZERO_PREFIX')='4096') then
                begin
                  if exesec.Size<4096 then
                    internalerror(2026112901);
                  inc(peoptheader.DataDirectory[idx].vaddr,4096);
                  dec(peoptheader.DataDirectory[idx].size,4096);
                end;"""
    source.write_text(text.replace(original, patched), encoding='utf-8', newline='\n')
    # 保留上游编译器在目标数据段写入的日期标记，避免资源布局之外的数据变化。
    version_source = compiler/'version.pas'
    version_text = version_source.read_text(encoding='utf-8')
    original_date = 'date_string = {$I %DATE%};'
    if version_text.count(original_date) != 1:
        raise ValueError('[resource-toolchain] unexpected compiler date declaration')
    version_source.write_text(version_text.replace(original_date, f"date_string = '{bootstrap_date}';"), encoding='utf-8', newline='\n')
    env = os.environ.copy()
    env['PATH'] = str(toolbin)+os.pathsep+env.get('PATH', '')
    env['TEMP'] = env['TMP'] = str(work)
    env.pop('CECLI_RSRC_ZERO_PREFIX', None)
    log = bindir/'compile.log'
    def run(arguments, cwd):
        with log.open('a', encoding='utf-8') as out:
            result = subprocess.run([str(arg) for arg in arguments], cwd=cwd, env=env, stdout=out, stderr=subprocess.STDOUT)
        if result.returncode:
            raise RuntimeError(f'[resource-toolchain] exit={result.returncode}; log={log}')
    log.write_text('FPC 3.2.2 private resource-layout compiler\n', encoding='utf-8')
    print('[resource-toolchain] building private FPC compiler', flush=True)
    run([toolbin/'make.exe', 'compiler', f'FPC={bootstrap}', 'OPT=-O2'], compiler)
    shutil.copy2(compiler/'ppcx64.exe', bindir/'ppcx64.exe')
    shutil.copy2(toolbin/'fpc.cfg', bindir/'fpc.cfg')
    shutil.copy2(ROOT/'ResourceCompiler.pas', bindir/'ResourceCompiler.pas')
    shutil.copy2(ROOT/'resource_object.py', bindir/'resource_object.py')
    run([bootstrap, '-O2', '-oResourceCompiler.exe', 'ResourceCompiler.pas'], bindir)
    (bindir/'resource-compiler.paths').write_text(str(toolbin/'fpcres.exe')+'\n'+sys.executable+'\n', encoding='utf-8')
    outputs = {name: sha(bindir/name) for name in ('ppcx64.exe', 'ResourceCompiler.exe', 'resource_object.py', 'resource-compiler.paths', 'fpc.cfg')}
    manifest_path.write_text(json.dumps(dict(inputs=inputs, outputs=outputs, patched_source_sha256=sha(source)), indent=2)+'\n', encoding='utf-8')
    print(f'[resource-toolchain] ready: {bindir}', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--toolchain', type=Path, required=True)
    parser.add_argument('--work', type=Path, required=True)
    args = parser.parse_args()
    try:
        prepare(args.toolchain.resolve(), args.work.resolve())
    except Exception as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
