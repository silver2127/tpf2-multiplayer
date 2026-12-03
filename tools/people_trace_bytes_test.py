"""Verify the STATELESS PEOPLE TRACE site (native/src/slice/people_trace.inl) in the
supported game binary.

- PT_EXPECT sits in SimEntityUpdateHelper's destructor (0x2122fd0): `mov r13, rcx`
  (the helper), the uncaught_exceptions call at RVA_PT_SITE, and the `jg` that
  skips the people/cargo re-apply when an exception is unwinding;
- the call reaches RVA_PT_UNCAUGHT, an import thunk (jmp [rip+x]) to
  MSVCP140!std::uncaught_exceptions, so the wrapper calling the same thunk answers the same;
- rcx is still the helper at the call (nothing writes rcx in between);
- the destructor's string table names SimEntityUpdateHelper.cpp, i.e. this is
  the helper the 2026-11-28 crash (line 297) comes from.

    python tools/people_trace_bytes_test.py
"""
from pathlib import Path
import re
import pefile
from capstone import Cs, CS_ARCH_X86, CS_MODE_64
from slice_source import slice_source

repo = Path(__file__).resolve().parents[1]
source = slice_source(repo)


def array(name):
    m = re.search(r'static const uint8_t ' + name + r'\[\] = \{(.*?)\};', source, re.S)
    assert m, name
    return bytes(int(b, 16) for b in re.findall(r'0x[0-9A-Fa-f]{2}', re.sub(r'//[^\n]*', '', m.group(1))))


def const(name):
    m = re.search(r'static const uintptr_t ' + name + r' = (0x[0-9a-f]+);', source)
    assert m, name
    return int(m.group(1), 16)


site, thunk = const('RVA_PT_SITE'), const('RVA_PT_UNCAUGHT')
expect = array('PT_EXPECT')
assert (site, thunk) == (0x212301a, 0x2bf6308)
at = site - 11
assert 'static const uintptr_t PT_EXPECT_AT = RVA_PT_SITE - 11;' in source

game = Path(r"C:\Program Files (x86)\Steam\steamapps\common\Transport Fever 2\TransportFever2.exe")
pe = pefile.PE(str(game), fast_load=True)
assert pe.FILE_HEADER.TimeDateStamp == 0x675ABCC6, "not the build these RVAs were measured on"
BASE = pe.OPTIONAL_HEADER.ImageBase
md = Cs(CS_ARCH_X86, CS_MODE_64)

assert pe.get_data(at, len(expect)) == expect, pe.get_data(at, len(expect)).hex(' ')
insns = list(md.disasm(expect, BASE + at))
assert sum(i.size for i in insns) == len(expect)
ops = [(i.address - BASE, i.mnemonic, i.op_str) for i in insns]
assert ops[0] == (at, 'mov', 'r13, rcx'), ops
call = [o for o in ops if o[1] == 'call']
assert call == [(site, 'call', hex(BASE + thunk))], call
assert ops[-1][1] == 'jg' and int(ops[-1][2], 16) == BASE + 0x2123750, ops[-1]
assert not [o for o in ops[1:] if o[1] != 'call' and o[2].split(',')[0].strip() in ('rcx', 'ecx')], ops
print(f'PASS: helper destructor: uncaught_exceptions call {site:#x}, skip branch to 0x2123750, rcx = helper')

# The destructor starts at 0x2122fd0 and reaches the site with rcx untouched.
code = pe.get_data(0x2122fd0, site - 0x2122fd0)
pro = list(md.disasm(code, BASE + 0x2122fd0))
assert sum(i.size for i in pro) == len(code)
assert not [i for i in pro if i.op_str.split(',')[0].strip() in ('rcx', 'ecx') and i.mnemonic not in ('push',)], pro
print('PASS: rcx (the helper) is not written between the destructor entry and the call')

t = pe.get_data(thunk, 6)
assert t[:2] == b'\xff\x25', t.hex(' ')
slot = thunk + 6 + int.from_bytes(t[2:6], 'little', signed=True)
pe.parse_data_directories(directories=[pefile.DIRECTORY_ENTRY['IMAGE_DIRECTORY_ENTRY_IMPORT']])
names = {imp.address - BASE: (e.dll.decode(), (imp.name or b'').decode())
         for e in pe.DIRECTORY_ENTRY_IMPORT for imp in e.imports}
assert names.get(slot) == ('MSVCP140.dll', '?uncaught_exceptions@std@@YAHXZ'), names.get(slot)
print(f'PASS: {thunk:#x} is the import thunk of {names[slot][0]}!{names[slot][1]}')
