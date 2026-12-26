"""Check the packaged client ABI, then seek through a generated silent PCM fixture on x64."""
import ctypes as c
import struct
import sys
import tempfile
import time
import wave
from pathlib import Path

dll = Path(sys.argv[1]).resolve()
arch = sys.argv[2]
with dll.open('rb') as fp:
    fp.seek(60)
    fp.seek(struct.unpack('<I', fp.read(4))[0])
    assert fp.read(4) == b'PE\x00\x00'
    assert struct.unpack('<H',fp.read(2))[0] == {'x64':0x8664,'arm64':0xaa64}[arch]
print('libmpv PE architecture verified:', arch)
if arch != 'x64':
    sys.exit(0)
lib = c.CDLL(str(dll))
ptr, string = c.c_void_p, c.c_char_p
def bind(name, result, *args):
    f = getattr(lib, 'mpv_'+name)
    f.restype, f.argtypes = result, args
    return f

create = bind('create',ptr)
option = bind('set_option_string',c.c_int,ptr,string,string)
init = bind('initialize',c.c_int,ptr)
command = bind('command_async',c.c_int,ptr,c.c_uint64,c.POINTER(string))
get = bind('get_property',c.c_int,ptr,string,c.c_int,ptr)
destroy = bind('terminate_destroy',None,ptr)
wait = bind('wait_event',ptr,ptr,c.c_double)
handle = create()
assert handle
def send(*args):
    assert command(handle,0,(string*(len(args)+1))(*args,None)) >= 0
def expect(prop, goal):
    value = c.c_double()
    deadline = time.monotonic()+6
    while time.monotonic()<deadline:
        wait(handle,0.03)
        if get(handle,prop,5,c.byref(value))>=0 and abs(value.value-goal)<0.2:
            return
    raise RuntimeError(f'libmpv {prop}: expected {goal}, saw {value.value}')
with tempfile.TemporaryDirectory() as tmp:
    try:
        for key,val in [(b'config',b'no'),(b'load-scripts',b'no'),(b'osc',b'no'),
                        (b'input-default-bindings',b'no'),(b'input-vo-keyboard',b'no'),
                        (b'osd-level',b'0'),(b'keep-open',b'yes'),(b'network-timeout',b'24'),
                        (b'hwdec',b'auto-safe'),(b'vo',b'null'),(b'ao',b'null'),(b'pause',b'yes')]:
            assert option(handle,key,val)>=0
        assert init(handle)>=0
        media = Path(tmp)/'seek.wav'
        with wave.open(str(media),'wb') as f:
            f.setparams((1,2,16000,0,'NONE','not compressed'))
            f.writeframes(bytes(16000*2*20))
        send(b'loadfile',str(media).encode())
        expect(b'duration',20)
        for position in [13,2,16,4]:
            send(b'seek',str(position).encode(),b'absolute+exact')
            expect(b'time-pos',position)
        for position in [2,11,4,15,3,9,7,17]:
            send(b'seek',str(position).encode(),b'absolute+exact')
        expect(b'time-pos',17)
        print('libmpv asynchronous seek and reverse seek OK')
    finally:
        destroy(handle)
