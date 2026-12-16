"""在资源 COFF 对象阶段保留 4 KB 空白；只处理链接输入，不改写 EXE。"""
import hashlib
import json
from pathlib import Path
import struct
import sys

PREFIX = 4096
MARKER = (10, 0x7F01, 0)


def align(value):
    return (value + 3) & ~3


def require(ok, message, offset=0):
    if not ok:
        raise ValueError(f'[resource-object] {message}; offset=0x{offset:X}')


def rebuild(data):
    require(len(data) >= 60, 'truncated COFF')
    machine, sections, stamp, symptr, symbols, optional, flags = struct.unpack_from('<HHIIIHH', data)
    require(machine == 0x8664 and sections == 1 and optional == 0, 'expected single-section AMD64 COFF')
    section = list(struct.unpack_from('<8sIIIIIIHHI', data, 20))
    name, _, _, size, raw, relptr, lineptr, relcount, linecount, _ = section
    require(name.rstrip(b'\0') == b'.rsrc' and not lineptr and not linecount, 'expected resource section', 20)
    require(raw + size <= len(data) and relptr + relcount * 10 <= len(data), 'section bounds', raw)
    require(symbols == 1 and symptr + 22 <= len(data), 'expected resource section symbol', symptr)
    require(data[symptr:symptr+8].rstrip(b'\0') == b'.rsrc', 'resource symbol name', symptr)
    require(struct.unpack_from('<Ih', data, symptr+8) == (0, 1), 'resource symbol value/section', symptr+8)
    blob = data[raw:raw+size]
    # 幂等：已留空的对象按新目录位置解析，再生成同一份内容。
    old_prefix = PREFIX if size > PREFIX and not any(blob[:PREFIX]) else 0
    seen, leaves, directories, names = set(), [], [], {}

    def take(offset, length):
        require(0 <= offset <= size and offset + length <= size, 'resource bounds', raw+offset)
        return blob[offset:offset+length]

    def walk(relative, path):
        position = old_prefix + relative
        require(position not in seen and len(path) < 3, 'directory cycle/depth', raw+position)
        seen.add(position)
        header = take(position, 16)
        named, ids = struct.unpack_from('<HH', header, 12)
        node = {'header': header[:12], 'children': []}
        directories.append(node)
        for i in range(named+ids):
            key, target = struct.unpack('<II', take(position+16+i*8, 8))
            if key & 0x80000000:
                where = old_prefix + (key & 0x7fffffff)
                length = struct.unpack('<H', take(where, 2))[0]
                encoded = take(where+2, length*2)
                key = encoded.decode('utf-16le')
                names[key] = encoded
            full = path+(key,)
            if target & 0x80000000:
                child = walk(target & 0x7fffffff, full)
            else:
                require(len(full) == 3, 'leaf depth', raw+position)
                where = old_prefix + target
                payload, length, codepage, reserved = struct.unpack('<IIII', take(where, 16))
                child = {'key': full, 'bytes': take(payload, length), 'codepage': codepage,
                         'reserved': reserved, 'old_entry': where}
                leaves.append(child)
            node['children'].append((key, child))
        node['children'].sort(key=lambda item: (0, tuple(struct.unpack('<'+'H'*(len(names[item[0]])//2), names[item[0]])))
                              if isinstance(item[0], str) else (1, item[0]))
        return node

    root = walk(0, ())
    require(len({leaf['key'] for leaf in leaves}) == len(leaves), 'duplicate leaf')
    require(any(leaf['key'] == MARKER and leaf['bytes'] == bytes(range(256)) for leaf in leaves), 'missing source marker')
    # 每个数据 RVA 必须确实有一条 AMD64_ADDR32NB 重定位。
    relocations = [struct.unpack_from('<IIH', data, relptr+i*10) for i in range(relcount)]
    require(sorted(relocations) == sorted((leaf['old_entry'], 0, 3) for leaf in leaves), 'unexpected relocations', relptr)
    cursor = 0
    for node in directories:
        node['offset'] = cursor
        cursor += 16 + len(node['children'])*8
    string_offsets = {}
    for key, encoded in names.items():
        string_offsets[key] = cursor
        cursor = align(cursor+2+len(encoded))
    for leaf in leaves:
        leaf['entry'] = cursor
        cursor += 16
    metadata_size = cursor
    shared = {}
    for leaf in leaves:
        payload = leaf['bytes']
        if payload not in shared:
            shared[payload] = PREFIX+cursor
            cursor += align(len(payload))
        leaf['payload'] = shared[payload]
    used = PREFIX+cursor
    require(used <= size, f'4 KB prefix exceeds original object capacity: used={used}, capacity={size}', raw)
    output = bytearray(size)
    for node in directories:
        position = PREFIX+node['offset']
        named = sum(isinstance(key, str) for key, _ in node['children'])
        output[position:position+12] = node['header']
        struct.pack_into('<HH', output, position+12, named, len(node['children'])-named)
        for i, (key, child) in enumerate(node['children']):
            name_id = (0x80000000 | string_offsets[key]) if isinstance(key, str) else key
            target = (0x80000000 | child['offset']) if 'children' in child else child['entry']
            struct.pack_into('<II', output, position+16+i*8, name_id, target)
    for key, encoded in names.items():
        position = PREFIX+string_offsets[key]
        struct.pack_into('<H', output, position, len(encoded)//2)
        output[position+2:position+2+len(encoded)] = encoded
    for leaf in leaves:
        struct.pack_into('<IIII', output, PREFIX+leaf['entry'], leaf['payload'], len(leaf['bytes']), leaf['codepage'], leaf['reserved'])
    for payload, position in shared.items():
        output[position:position+len(payload)] = payload
    new_rel = b''.join(struct.pack('<IIH', PREFIX+leaf['entry'], 0, 3) for leaf in leaves)
    new_raw, new_relptr = 60, 60+size
    new_symptr = new_relptr+len(new_rel)
    section[4], section[5], section[7] = new_raw, new_relptr, len(leaves)
    header = struct.pack('<HHIIIHH', machine, sections, stamp, new_symptr, symbols, optional, flags)
    result = header+struct.pack('<8sIIIIIIHHI', *section)+output+new_rel+data[symptr:]
    details = dict(prefix_bytes=PREFIX, first_4kb_zero=not any(output[:PREFIX]), object_capacity=size,
                   used_bytes=used, metadata_bytes=metadata_size, leaf_count=len(leaves),
                   shared_payload_savings=sum(align(len(leaf['bytes'])) for leaf in leaves)-sum(align(len(b)) for b in shared),
                   payload_sha256=[dict(key=leaf['key'], sha256=hashlib.sha256(leaf['bytes']).hexdigest()) for leaf in leaves])
    return result, details


def main():
    path = Path(sys.argv[1]).resolve()
    before = path.read_bytes()
    after, details = rebuild(before)
    # 二次生成应完全相同；目录/重定位错误会在交给链接器前失败。
    require(rebuild(after)[0] == after, 'non-idempotent layout')
    path.write_bytes(after)
    path.with_suffix('.layout.json').write_text(json.dumps(details, indent=2, ensure_ascii=False)+'\n', encoding='utf-8')
    print(f'[resource-object] prefix=4096 used={details["used_bytes"]} capacity={details["object_capacity"]} leaves={details["leaf_count"]}')


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
