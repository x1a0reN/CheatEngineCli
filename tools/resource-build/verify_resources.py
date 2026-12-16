"""只读验证源码构建的资源；不会改写 PE。Python 3.12，仅标准库。"""
import argparse
import ctypes
from ctypes import wintypes as w
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import sys

MARKER = (10, 0x7F01, 0)
PAYLOAD = bytes(range(256))
ZERO_PREFIX = 4096
APP_METADATA_TYPES = (3, 14, 16, 24)
OMITTED_GUI_LEAVES = {
    (10, 'IMAGES_CELOGO', 1033),
    (10, 'BUILDIN_ACTIVATE', 1033),
    (10, 'BUILDIN_DEACTIVATE', 1033),
}


def parse_res_file(path):
    data = Path(path).read_bytes()
    off = 0
    leaves = {}
    while off < len(data):
        dsize, hsize = struct.unpack_from('<II', data, off)
        pos = off + 8
        def read_id(p):
            w0 = struct.unpack_from('<H', data, p)[0]
            if w0 == 0xFFFF:
                return struct.unpack_from('<H', data, p + 2)[0], p + 4
            end = p
            while struct.unpack_from('<H', data, end)[0] != 0:
                end += 2
            return data[p:end].decode('utf-16le'), end + 2
        t, pos = read_id(pos)
        n, pos = read_id(pos)
        pos = (pos + 3) & ~3
        _, _, lang, _, _ = struct.unpack_from('<IHHII', data, pos)
        payload = data[off + hsize : off + hsize + dsize]
        if not (t == 0 and n == 0 and dsize == 0):
            leaves[(t, n, lang)] = payload
        off = ((off + hsize + dsize) + 3) & ~3
    return leaves


def sha(data):
    return hashlib.sha256(data).hexdigest()


class PE:
    def __init__(self, path):
        self.path = Path(path).resolve()
        self.data = self.path.read_bytes()
        self.need(self.data[:2] == b'MZ', 'DOS signature', 0)
        pe = self.unpack('<I', 0x3C)[0]
        self.need(self.data[pe:pe+4] == b'PE\0\0', 'PE signature', pe)
        self.need(self.unpack('<H', pe+4)[0] == 0x8664, 'x64 machine', pe+4)
        count = self.unpack('<H', pe+6)[0]
        opt_size = self.unpack('<H', pe+20)[0]
        opt = pe+24
        self.need(self.unpack('<H', opt)[0] == 0x20B, 'PE32+', opt)
        self.dd_offset = opt+128
        self.rva, self.size = self.unpack('<II', self.dd_offset)
        self.entry = self.unpack('<I', opt+16)[0]
        self.image_size = self.unpack('<I', opt+56)[0]
        table = opt+opt_size
        self.table = self.data[table:table+40*count]
        self.sections = []
        for i in range(count):
            name, vs, va, rs, raw = self.unpack('<8sIIII', table+40*i)
            self.need(raw+rs <= len(self.data), 'section raw bounds', table+40*i)
            self.sections.append(dict(name=name.rstrip(b'\0').decode('ascii'), virtual_size=vs,
                                      rva=va, raw_size=rs, raw_offset=raw))
        self.section = next(s for s in self.sections if s['name'] == '.rsrc')
        s = self.section
        self.need(s['rva'] <= self.rva and self.rva+self.size <= s['rva']+s['virtual_size'],
                  'resource directory bounds', self.dd_offset)
        self.base = s['raw_offset']+self.rva-s['rva']
        self.leaves = {}
        self.metadata_end = 0
        self.payload_start = self.size
        self.payload_end = 0
        self.visited = set()
        self.walk(0, ())
        self.need(self.metadata_end <= self.payload_start, 'directories precede payloads', self.base)

    def need(self, condition, message, offset):
        if not condition:
            raise ValueError(f'[parse/verify] {self.path}: {message}; offset=0x{offset:X}')

    def unpack(self, fmt, offset):
        self.need(0 <= offset and offset+struct.calcsize(fmt) <= len(self.data), 'file bounds', offset)
        return struct.unpack_from(fmt, self.data, offset)

    def relative(self, offset, size, align=4):
        self.need(offset % align == 0 and 0 <= offset and offset+size <= self.size,
                  'resource relative bounds/alignment', self.base+offset)
        self.metadata_end = max(self.metadata_end, offset+size)
        return self.base+offset

    def walk(self, offset, path):
        self.need(offset not in self.visited and len(path) < 3, 'resource cycle/depth', self.base+offset)
        self.visited.add(offset)
        pos = self.relative(offset, 16)
        named, ids = self.unpack('<HH', pos+12)
        self.relative(offset, 16+8*(named+ids))
        order = []
        for i in range(named+ids):
            key, child = self.unpack('<II', pos+16+i*8)
            self.need(bool(key >> 31) == (i < named), 'named entries first', pos+16+i*8)
            if key >> 31:
                string_offset = key & 0x7FFFFFFF
                string_pos = self.relative(string_offset, 2, 2)
                size = self.unpack('<H', string_pos)[0]*2
                self.relative(string_offset, size+2, 2)
                units = self.unpack('<'+'H'*(size//2), string_pos+2)
                key = self.data[string_pos+2:string_pos+2+size].decode('utf-16le')
                order.append((0, units))
            else:
                order.append((1, key))
            full_key = path+(key,)
            if child >> 31:
                self.walk(child & 0x7FFFFFFF, full_key)
            else:
                self.need(len(full_key) == 3 and full_key not in self.leaves, 'leaf depth/duplicate', pos)
                dp = self.relative(child, 16)
                rva, length, codepage, reserved = self.unpack('<IIII', dp)
                delta = rva-self.rva
                self.need(rva % 4 == 0 and 0 <= delta and delta+length <= self.size,
                          'payload RVA/bounds/alignment', dp)
                s = self.section
                self.need(rva+length <= s['rva']+s['raw_size'], 'payload raw bounds', dp)
                raw = self.base+delta
                payload = self.data[raw:raw+length]
                self.need(len(payload) == length, 'truncated payload', raw)
                self.leaves[full_key] = dict(bytes=payload, sha256=sha(payload), size=length,
                                           codepage=codepage, reserved=reserved, rva=rva)
                self.payload_start = min(self.payload_start, delta)
                self.payload_end = max(self.payload_end, delta+length)
        self.need(order == sorted(order) and len(order) == len(set(order)), 'directory order/duplicate', pos)

    def require_zero_prefix(self):
        start = self.section['raw_offset']
        self.need(self.rva - self.section['rva'] == ZERO_PREFIX,
                  'resource directory must start at .rsrc+0x1000', self.dd_offset)
        self.need(not any(self.data[start:start+ZERO_PREFIX]),
                  'first 4096 resource bytes must be zero', start)

    def summary(self):
        start = self.section['raw_offset']
        return dict(file=str(self.path), sha256=sha(self.data), file_size=len(self.data),
                    types=list(dict.fromkeys(key[0] for key in self.leaves)), leaves=len(self.leaves),
                    resource_rva=hex(self.rva), resource_size=self.size, section=self.section,
                    directory_end=self.metadata_end, payload_start=self.payload_start,
                    payload_end=self.payload_end, entry=hex(self.entry), image_size=self.image_size,
                    directory_offset_in_section=self.rva-self.section['rva'],
                    first_2kb_zero=not any(self.data[start:start+2048]),
                    first_4kb_zero=not any(self.data[start:start+ZERO_PREFIX]),
                    first_4kb_sha256=sha(self.data[start:start+ZERO_PREFIX]))


def windows_resources(pe):
    # 数据文件方式装载不运行 EXE 初始化；实际运行由 CLI 命令另外验证。
    k = ctypes.WinDLL('kernel32', use_last_error=True)
    declarations = {
        'LoadLibraryExW': ([w.LPCWSTR, w.HANDLE, w.DWORD], w.HMODULE),
        'FindResourceExW': ([w.HMODULE, ctypes.c_void_p, ctypes.c_void_p, w.WORD], ctypes.c_void_p),
        'FindResourceW': ([w.HMODULE, ctypes.c_void_p, ctypes.c_void_p], ctypes.c_void_p),
        'LoadResource': ([w.HMODULE, ctypes.c_void_p], ctypes.c_void_p),
        'LockResource': ([ctypes.c_void_p], ctypes.c_void_p),
        'SizeofResource': ([w.HMODULE, ctypes.c_void_p], w.DWORD),
        'FreeLibrary': ([w.HMODULE], w.BOOL),
    }
    for name, (args, result) in declarations.items():
        func = getattr(k, name)
        func.argtypes, func.restype = args, result
    module = k.LoadLibraryExW(str(pe.path), None, 0x22)
    if not module:
        raise ctypes.WinError(ctypes.get_last_error())
    def key_arg(key):
        return ctypes.c_void_p(key) if isinstance(key, int) else ctypes.cast(ctypes.c_wchar_p(key), ctypes.c_void_p)
    read = []
    try:
        for key, leaf in pe.leaves.items():
            t, name, lang = key
            resource = k.FindResourceExW(module, key_arg(t), key_arg(name), lang)
            if not resource:
                raise RuntimeError(f'[verify] FindResourceExW {key}: {ctypes.get_last_error()}')
            loaded = k.LoadResource(module, resource)
            address = k.LockResource(loaded)
            size = k.SizeofResource(module, resource)
            if not loaded or (size and not address):
                raise RuntimeError(f'[verify] LoadResource/LockResource {key}: {ctypes.get_last_error()}')
            data = ctypes.string_at(address, size)
            if data != leaf['bytes']:
                raise RuntimeError(f'[verify] Windows resource mismatch: {key}')
            if t in (3, 14, 16, 24) and not k.FindResourceW(module, key_arg(name), key_arg(t)):
                raise RuntimeError(f'[verify] FindResourceW {key}: {ctypes.get_last_error()}')
            read.append(dict(key=key, size=size, sha256=sha(data)))
    finally:
        k.FreeLibrary(module)
    return read


def shape(value):
    if isinstance(value, dict):
        return {k: shape(v) for k, v in value.items()}
    if isinstance(value, list):
        unique = {json.dumps(shape(v), sort_keys=True) for v in value}
        return ['array', sorted(unique)]
    return type(value).__name__


def run_commands(executable):
    results = []
    for command in [['version'], ['process', 'find', '--name', 'notepad.exe', '--exact'],
                    ['process', 'list', '--limit', '5']]:
        proc = subprocess.run([str(executable), *command], cwd=executable.parent,
                              capture_output=True, text=True, encoding='utf-8', timeout=45)
        try:
            payload = json.loads(proc.stdout)
        except ValueError as error:
            raise RuntimeError(f'[verify] CLI {command}: exit={proc.returncode} stdout={proc.stdout!r} stderr={proc.stderr!r}') from error
        if proc.returncode or payload.get('ok') is not True:
            raise RuntimeError(f'[verify] CLI {command}: exit={proc.returncode} stdout={proc.stdout!r} stderr={proc.stderr!r}')
        normalized = payload
        if command[:2] == ['process', 'list'] and isinstance(payload.get('data', {}).get('results'), list):
            # 不同内存通道对受保护系统进程的查询可能返回 query_error，比较格式时过滤单项权限差异。
            filtered = [item for item in payload['data']['results'] if not (isinstance(item, dict) and 'query_error' in item)]
            if filtered:
                normalized = dict(payload, data=dict(payload['data'], results=filtered))
        results.append(dict(argv=command, exit_code=proc.returncode, stdout=proc.stdout,
                            stderr=proc.stderr, shape=shape(normalized)))
    return results


def compare(before, after, commands, app_res=None):
    after.require_zero_prefix()
    app_leaves = parse_res_file(app_res) if app_res else None
    if app_leaves is not None:
        # 校验来自 cecli-app.rc 的应用元数据资源精确匹配源码编译输出，其余 LCL/引擎资源与基线逐字节一致。
        for key, expected_bytes in app_leaves.items():
            actual = after.leaves.get(key)
            if actual is None or actual['bytes'] != expected_bytes:
                raise RuntimeError(f'[verify] App resource mismatch: {key}')
        before_core = {k: v for k, v in before.leaves.items()
                       if k[0] not in APP_METADATA_TYPES and k not in OMITTED_GUI_LEAVES}
        after_core = {k: v for k, v in after.leaves.items()
                      if k[0] not in APP_METADATA_TYPES}
        missing = set(before_core) - set(after_core)
        extra = set(after_core) - set(before_core)
        changed = [k for k in before_core if k in after_core and before_core[k]['bytes'] != after_core[k]['bytes']]
        expected_extra = set() if MARKER in before_core else {MARKER}
        if missing or changed or extra != expected_extra or after.leaves.get(MARKER, {}).get('bytes') != PAYLOAD:
            raise RuntimeError(f'[verify] core resources: missing={missing}, changed={changed}, extra={extra}')
        for key in before_core:
            for field in ('codepage', 'reserved'):
                if before_core[key][field] != after_core[key][field]:
                    raise RuntimeError(f'[verify] Resource metadata changed: {key} {field}')
    else:
        missing = set(before.leaves)-set(after.leaves)
        extra = set(after.leaves)-set(before.leaves)
        changed = [key for key in before.leaves if key in after.leaves and
                   before.leaves[key]['bytes'] != after.leaves[key]['bytes']]
        expected_extra = set() if MARKER in before.leaves else {MARKER}
        if missing or changed or extra != expected_extra or after.leaves.get(MARKER, {}).get('bytes') != PAYLOAD:
            raise RuntimeError(f'[verify] resources: missing={missing}, changed={changed}, extra={extra}')
        for key in before.leaves:
            for field in ('codepage', 'reserved'):
                if before.leaves[key][field] != after.leaves[key][field]:
                    raise RuntimeError(f'[verify] Resource metadata changed: {key} {field}')
    if before.summary()['types'] != after.summary()['types']:
        raise RuntimeError('[verify] Top-level resource types changed')
    if after.size > before.section['raw_size'] or after.section['raw_size'] > before.section['raw_size']:
        raise RuntimeError('[verify] Rebuilt resources exceed original section capacity')
    before_sects = [s['name'] for s in before.sections if s['name'] != '/4']
    after_sects = [s['name'] for s in after.sections if s['name'] != '/4']
    if before_sects != after_sects:
        raise RuntimeError(f'[verify] Section count/order changed: {before_sects} vs {after_sects}')
    s = after.section
    tail = after.data[after.base+after.payload_end:s['raw_offset']+s['raw_size']]
    if any(tail):
        raise RuntimeError('[verify] Resource section trailing padding is not zero')
    original_reads = windows_resources(before)
    output_reads = windows_resources(after)
    section_hashes = []
    for old in before.sections:
        new = next((s for s in after.sections if s['name'] == old['name']), None)
        old_hash = sha(before.data[old['raw_offset']:old['raw_offset']+old['raw_size']])
        new_hash = None if new is None else sha(after.data[new['raw_offset']:new['raw_offset']+new['raw_size']])
        section_hashes.append(dict(name=old['name'], before=old_hash, after=new_hash, identical=old_hash == new_hash))
    before_commands = run_commands(before.path) if commands else []
    after_commands = run_commands(after.path) if commands else []
    same_shape = all(a['shape'] == b['shape'] for a, b in zip(before_commands, after_commands))
    if not same_shape:
        raise RuntimeError('[verify] CLI JSON formats differ')
    # 源码重编译如实报告 PE 差异，不把资源保真冒充仅资源段二进制补丁。
    old_masked, new_masked = bytearray(before.data), bytearray(after.data)
    for pe, masked in [(before, old_masked), (after, new_masked)]:
        s = pe.section
        masked[s['raw_offset']:s['raw_offset']+s['raw_size']] = bytes(s['raw_size'])
        masked[pe.dd_offset:pe.dd_offset+8] = bytes(8)
    return dict(status='PASS', mode='source-rebuild', before=before.summary(), after=after.summary(),
                original_leaf_sha256=original_reads, output_leaf_sha256=output_reads,
                marker=dict(key=MARKER, size=256, sha256=sha(PAYLOAD)),
                zero_prefix=dict(bytes=ZERO_PREFIX, first_2kb_zero=True, first_4kb_zero=True,
                                 directory_offset=ZERO_PREFIX, sha256=sha(bytes(ZERO_PREFIX))),
                windows_api='FindResourceExW/FindResourceW/LoadResource/LockResource: PASS',
                pe_comparison=dict(entry_identical=before.entry == after.entry,
                                   size_of_image_identical=before.image_size == after.image_size,
                                   section_table_identical=before.table == after.table,
                                   only_rsrc_and_directory_differ=old_masked == new_masked,
                                   sections=section_hashes),
                commands_before=before_commands, commands_after=after_commands, json_format_identical=same_shape)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='mode', required=True)
    inspect = sub.add_parser('inspect')
    inspect.add_argument('--file', type=Path, required=True)
    inspect.add_argument('--require-marker', action='store_true')
    inspect.add_argument('--require-zero-prefix', action='store_true')
    check = sub.add_parser('compare')
    check.add_argument('--before', type=Path, required=True)
    check.add_argument('--after', type=Path, required=True)
    check.add_argument('--log', type=Path, required=True)
    check.add_argument('--commands', action='store_true')
    check.add_argument('--app-res', type=Path, default=None)
    args = parser.parse_args()
    try:
        if args.mode == 'inspect':
            pe = PE(args.file)
            if args.require_marker and pe.leaves.get(MARKER, {}).get('bytes') != PAYLOAD:
                raise RuntimeError('[verify] Missing or invalid RCDATA/0x7F01/0x0000')
            if args.require_zero_prefix:
                pe.require_zero_prefix()
            result = pe.summary()
        else:
            result = compare(PE(args.before), PE(args.after), args.commands, args.app_res)
        code = 0
    except Exception as error:
        result, code = dict(status='FAIL', stage='parse/verify', error=str(error)), 1
    if getattr(args, 'log', None):
        args.log.parent.mkdir(parents=True, exist_ok=True)
        args.log.write_text(json.dumps(result, indent=2, ensure_ascii=False)+'\n', encoding='utf-8')
        print(json.dumps(dict(status=result.get('status'), log=str(args.log), error=result.get('error')), ensure_ascii=False))
    else:
        print(json.dumps(result, ensure_ascii=False))
    return code


if __name__ == '__main__':
    sys.exit(main())
