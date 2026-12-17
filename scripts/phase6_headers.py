"""Check row layout independently of RTL and HM reconstruction."""
import re

if not __debug__:
    raise RuntimeError("Verification requires Python assertions. Run without -O.")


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
    nx,ny = ((layout >> 16)&255)+1, (layout>>24)+1
    if nx*ny>1:
        units_rs = [(y*rows//ny)*cols + x*cols//nx for y in range(ny) for x in range(nx)]
    else:
        units_rs = [y*cols for y in range(rows)]
    independent = (layout & 255) or len(units_rs)
    interval = (layout >> 8) & 255
    expected = []
    for start in range(0, len(units_rs), independent):
        for y in range(start, min(len(units_rs), start+independent), interval or independent):
            expected.append((units_rs[y], y != start))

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


def check_entries(data, rtl_log, decoder_log):
    """Use pre-DDR CABAC bytes and independently escape each aligned subset."""
    stream = bytearray()
    expected, offsets, payloads = [], [], []
    epbs = zeros = 0
    for kind, value in re.findall(r'P6_(BYTE|END) ([0-9a-fA-F]+)', rtl_log):
        if kind == 'BYTE':
            byte = int(value,16)
            if zeros == 2 and byte <= 3:
                stream.append(3)
                zeros = 0
                epbs += 1
            stream.append(byte)
            zeros = zeros+1 if byte == 0 else 0
        else:
            assert stream and stream[-1] != 0
            if int(value):
                offsets.append(len(stream)-sum(offsets))
            else:
                expected.append(offsets)
                offsets = []
                payloads.append(bytes(stream))
                stream.clear()
            zeros = 0
    units = list(vcl_units(data))
    assert len(payloads) == len(units) and not stream and not offsets
    for (_, payload), raw in zip(units, payloads):
        k = payload.rfind(raw)
        assert k>0 and re.fullmatch(b'(?:\x00\x00\x03)*', payload[k+len(raw):])
    tokens = re.findall(r'parsed (num_entry_point_offsets|entry_point_offset_minus1|offset_len_minus1) = (\d+)', decoder_log)
    golden = []
    def ue(value):
        bits = f'{value+1:b}'
        return '0'*(len(bits)-1)+bits

    traced = []
    for i, sizes in enumerate(expected):
        start = len(golden)
        bits = ue(len(sizes))
        golden.append(('num_entry_point_offsets',str(len(sizes))))
        if sizes:
            golden.append(('offset_len_minus1',str(max(1,(max(sizes)-1).bit_length())-1)))
            golden.extend(('entry_point_offset_minus1',str(size-1)) for size in sizes)
            width = max(1,(max(sizes)-1).bit_length())
            bits += ue(width-1) + ''.join(f'{v-1:0{width}b}' for v in sizes)
        payload = units[i][1]
        header = payload[:payload.rindex(payloads[i])].replace(b'\x00\x00\x03',b'\x00\x00')
        assert ''.join(f'{v:08b}' for v in header).rstrip('0').endswith(bits+'1')
        # TAppDecoder parses the first slice of each following picture
        # once as lookahead and once again after output of the previous POC.
        traced.extend(golden[start:] * (2 if i and payload[0]&128 else 1))
    if tokens:
        assert tokens in (golden, traced), (tokens[:20], traced[:20])
    print('PASS escaped subsets',expected,'EPBs',epbs)
