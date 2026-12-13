"""Check row layout independently of RTL and HM reconstruction."""
import re


def vcl_units(data):
    for nal in re.split(b'\x00\x00\x00?\x01', data):
        if len(nal) < 2:
            continue
        nal_type = (nal[0] >> 1) & 63
        if nal_type < 32:
            yield nal_type, nal[2:]


def check_segments(data, frames, width, height, layout):
    cols = (width + 63) // 64
    rows = (height + 63) // 64
    bits = (cols * rows - 1).bit_length()
    independent = (layout & 255) or rows
    interval = (layout >> 8) & 255
    expected = []
    for start in range(0, rows, independent):
        for y in range(start, min(rows, start+independent), interval or independent):
            expected.append((y*cols, y != start))

    units = list(vcl_units(data))
    assert len(units) == len(expected)*frames, (len(units), expected, frames)
    for (nal_type, payload), (addr, dep) in zip(units, expected * frames):
        prefix = ''.join(f'{v:08b}' for v in payload[:6].replace(b'\x00\x00\x03', b'\x00\x00'))
        wanted = str(int(addr == 0)) + ('0' if 16 <= nal_type <= 23 else '') + '1'
        if addr:
            if interval:
                wanted += str(int(dep))
            wanted += f'{addr:0{bits}b}'
        assert prefix.startswith(wanted), (addr, dep, wanted, prefix)
    print(f'PASS {bits}-bit slice addresses, {len(units)} VCL NALs, {expected}')
