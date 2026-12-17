"""Emit the bounded balanced-GOP lookup used in gop_controller.v."""
def order(lo,hi,d):
    if hi-lo<2:
        return []
    m=(lo+hi)//2
    return [(m,lo,hi,d)]+order(lo,m,d+1)+order(m,hi,d+1)

def ue(n):
    return '0'*((n+1).bit_length()-1)+bin(n+1)[2:]

def table():
    for size in (1,2,4,8,16):
        seq=[(size,0,0,0)]+order(0,size,1)
        for i,(x,l,h,d) in enumerate(seq):
            # Keep the base until transfer to LT and all live bracket endpoints.
            past={a[0] for a in seq[:i]}
            keep={0}|{c for z,y,w,k in seq[i:] for c in (y,w) if c in past}
            lists=[sorted((v-x)*sign for v in keep if (v-x)*sign>0) for sign in (-1,1)]
            st='0'+''.join(ue(len(a)) for a in lists)
            for sign,delta in zip((-1,1),lists):
                prev=0
                for n in delta:
                    st+=ue(n-prev-1)+str(int(x+n*sign in (l,h)))
                    prev=n
            mask=sum(1<<n for n in keep)
            assert len(st)<=32 and len(keep)<=5
            yield (f"            5'd{size+i}: schedule={{5'd{x},5'd{l},5'd{h},3'd{d},"
                   f"17'h{mask:05x},6'd{len(st)},32'h{int(st,2):08x}}};")

if __name__=='__main__':
    print(chr(10).join(table()))
