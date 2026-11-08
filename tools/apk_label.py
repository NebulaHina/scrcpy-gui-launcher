# -*- coding: utf-8 -*-
"""Read an Android APK's application label out of AndroidManifest.xml + resources.arsc.

Input: a directory containing AndroidManifest.xml and resources.arsc (pulled from the APK).
Output: the best-matching label (prefers Simplified Chinese, then Traditional, then default).
"""
import struct
import sys


class Reader(object):
    def __init__(self, data):
        self.d = data

    def u8(self, o):
        return self.d[o]

    def u16(self, o):
        return struct.unpack_from('<H', self.d, o)[0]

    def u32(self, o):
        return struct.unpack_from('<I', self.d, o)[0]


def parse_string_pool(rd, start):
    """Return (strings, chunk_size)."""
    hsize = rd.u16(start + 2)
    size = rd.u32(start + 4)
    count = rd.u32(start + 8)
    flags = rd.u32(start + 16)
    strings_start = rd.u32(start + 20)
    utf8 = (flags & 0x100) != 0
    offsets = [rd.u32(start + hsize + 4 * i) for i in range(count)]
    base = start + strings_start
    out = []
    for off in offsets:
        p = base + off
        if utf8:
            # utf16 length then utf8 length, each 1-2 bytes
            n = rd.d[p]
            if n & 0x80:
                n = ((n & 0x7F) << 8) | rd.d[p + 1]
                p += 2
            else:
                p += 1
            n2 = rd.d[p]
            if n2 & 0x80:
                n2 = ((n2 & 0x7F) << 8) | rd.d[p + 1]
                p += 2
            else:
                p += 1
            raw = rd.d[p:p + n2]
            out.append(raw.decode('utf-8', 'replace'))
        else:
            n = rd.u16(p)
            if n & 0x8000:
                n = ((n & 0x7FFF) << 16) | rd.u16(p + 2)
                p += 4
            else:
                p += 2
            raw = rd.d[p:p + n * 2]
            out.append(raw.decode('utf-16-le', 'replace'))
    return out, size


def parse_axml(data):
    """Return dict of the <application> element attributes as {name: (dataType, data, rawValue)}."""
    rd = Reader(data)
    strings = []
    pos = 8
    result = {}
    while pos + 8 <= len(data):
        ctype = rd.u16(pos)
        hsize = rd.u16(pos + 2)
        size = rd.u32(pos + 4)
        if size < 8:
            break
        if ctype == 0x0001:
            strings, _ = parse_string_pool(rd, pos)
        elif ctype == 0x0102:  # START_ELEMENT
            ns = rd.u32(pos + 16)
            name = rd.u32(pos + 20)
            attr_start = rd.u16(pos + 24)
            attr_size = rd.u16(pos + 26)
            attr_count = rd.u16(pos + 28)
            elname = strings[name] if name < len(strings) else ''
            if elname == 'application':
                abase = pos + 16 + attr_start
                for i in range(attr_count):
                    a = abase + i * attr_size
                    a_ns = rd.u32(a)
                    a_name = rd.u32(a + 4)
                    a_raw = rd.u32(a + 8)
                    dtype = rd.u8(a + 15)
                    adata = rd.u32(a + 16)
                    nm = strings[a_name] if a_name < len(strings) else ''
                    raw = strings[a_raw] if 0 < a_raw < len(strings) else None
                    result[nm] = (dtype, adata, raw)
                return result
        pos += size
    return result


def parse_arsc(data, want_ids):
    """Resolve the given resource ids to strings, preferring zh-CN / zh-TW configs."""
    rd = Reader(data)
    global_strings = []
    best = {}  # resid -> (score, value)

    def locale_score(lang, region):
        if lang == 'zh':
            if region in ('CN', 'SG', 'Hans') or region == '':
                return 100
            if region in ('TW', 'HK', 'MO', 'Hant'):
                return 90
            return 80
        if lang == '':
            return 50
        return 10

    pos = rd.u16(2)  # skip the ResTable_header (12 bytes), not just the chunk header
    while pos + 8 <= len(data):
        ctype = rd.u16(pos)
        hsize = rd.u16(pos + 2)
        size = rd.u32(pos + 4)
        if size < 8:
            break
        if ctype == 0x0001:
            global_strings, _ = parse_string_pool(rd, pos)
        elif ctype == 0x0200:  # package
            pkg_id = rd.u32(pos + 8)
            type_strings = []
            p = pos + hsize
            while p + 8 <= pos + size:
                c2 = rd.u16(p)
                h2 = rd.u16(p + 2)
                s2 = rd.u32(p + 4)
                if s2 < 8:
                    break
                if c2 == 0x0001:
                    type_strings, _ = parse_string_pool(rd, p)
                elif c2 == 0x0201:  # type
                    type_id = rd.u8(p + 8)
                    entry_count = rd.u32(p + 12)
                    entries_start = rd.u32(p + 16)
                    # config
                    cfg_off = p + 20
                    cfg_size = rd.u32(cfg_off)
                    lang = ''
                    region = ''
                    if cfg_size >= 9:
                        lang = data[cfg_off + 8:cfg_off + 10].decode('ascii', 'ignore').strip('\x00')
                    if cfg_size >= 11:
                        region = data[cfg_off + 10:cfg_off + 12].decode('ascii', 'ignore').strip('\x00')
                    flags = rd.u8(p + 9)
                    offs = []
                    if flags & 0x01:  # sparse
                        n = entry_count
                        for i in range(n):
                            idx = rd.u16(p + 20 + cfg_size + i * 4)
                            off = rd.u16(p + 20 + cfg_size + i * 4 + 2) * 4
                            offs.append((idx, off))
                    elif flags & 0x02:  # 16-bit offsets
                        for i in range(entry_count):
                            off = rd.u16(p + 20 + cfg_size + i * 2) * 4
                            if off != 0xFFFF * 4:
                                offs.append((i, off))
                    else:
                        for i in range(entry_count):
                            off = rd.u32(p + 20 + cfg_size + i * 4)
                            if off != 0xFFFFFFFF:
                                offs.append((i, off))
                    sc = locale_score(lang, region)
                    for idx, off in offs:
                        resid = (pkg_id << 24) | (type_id << 16) | idx
                        if resid not in want_ids:
                            continue
                        e = p + entries_start + off
                        e_size = rd.u16(e)
                        e_flags = rd.u16(e + 2)
                        if e_flags & 0x0001:  # complex entry
                            continue
                        v = e + e_size
                        dtype = rd.u8(v + 3)
                        vdata = rd.u32(v + 4)
                        if dtype != 0x03:  # TYPE_STRING
                            continue
                        if vdata < len(global_strings):
                            val = global_strings[vdata]
                            if resid not in best or sc > best[resid][0]:
                                best[resid] = (sc, val)
                p += s2
        pos += size
    return {k: v[1] for k, v in best.items()}


def app_label(folder):
    man = open(folder + '/AndroidManifest.xml', 'rb').read()
    attrs = parse_axml(man)
    label = attrs.get('label')
    if not label:
        return None
    dtype, data, raw = label
    if dtype == 0x03 and raw:
        return raw
    if dtype == 0x01 and data:
        arsc = open(folder + '/resources.arsc', 'rb').read()
        got = parse_arsc(arsc, {data})
        return got.get(data)
    return raw


if __name__ == '__main__':
    print(app_label(sys.argv[1]))
