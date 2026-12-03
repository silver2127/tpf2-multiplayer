// people_trace.inl -- part of tpf2_slice.dll: included by slice_hook.cpp in this order, one translation unit.
// STATELESS PEOPLE TRACE (diagnostic, always on, changes nothing)
//
// Players' saves crash with SimEntityUpdateHelper.cpp:297 when the game next
// updates a building whose resident has NO state component at all (no
// SIM_ENTITY_AT_BUILDING / _MOVING / _IDLE / _AT_TERMINAL / _AT_VEHICLE). The
// save is broken in vanilla too (2026-11-28: two such people in 5576; the
// crash comes at a fixed game time whenever the save is loaded).
//
// How a person loses every state (build 35924): a building change keeps a
// SimEntityUpdateHelper on its stack. Its constructor (0x2121a40) gathers the
// people the change affects and PrepareSimPersonData (0x212ca50) REMOVES their
// state components; its destructor (0x2122fd0) puts them back. But the
// destructor first calls std::uncaught_exceptions() (0x212301a) and, when an
// exception is unwinding through it, skips the whole re-apply (jg 0x2123750).
// So any exception thrown during a building change -- an engine assert, a Lua
// error out of a construction script -- that something further up then catches
// leaves those people stateless, and play goes on until the game trips over
// them later.
//
// This hook makes that moment visible: the call at 0x212301a is pointed at a
// wrapper that calls the same import and, when it reports an exception in
// flight, logs it to tpf2_slice.log with the time and the return addresses of
// the stack (exe RVAs), which name the building change and whoever catches the
// exception. It returns the engine's own answer, so the game decides exactly
// as before. The mod's Lua (hash.lua, CM.statelessCheck) counts stateless
// people at every hash and names them when the count rises.
static const uintptr_t RVA_PT_SITE = 0x212301a;     // call std::uncaught_exceptions (import thunk)
static const uintptr_t RVA_PT_UNCAUGHT = 0x2bf6308; // the thunk: jmp [MSVCP140!std::uncaught_exceptions]
static const uint8_t PT_EXPECT[] = {
    0x4C, 0x8B, 0xE9,                          // mov r13, rcx          (the helper)
    0x48, 0x89, 0x4D, 0x18,                    // mov [rbp+0x18], rcx
    0x48, 0x89, 0x4D, 0x28,                    // mov [rbp+0x28], rcx
    0xE8, 0xE9, 0x32, 0xAD, 0x00,              // call 0x2bf6308        (0x212301a)
    0x85, 0xC0,                                // test eax, eax
    0x0F, 0x8F, 0x29, 0x07, 0x00, 0x00         // jg 0x2123750          (skip the re-apply)
};
static const uintptr_t PT_EXPECT_AT = RVA_PT_SITE - 11;
static const uint8_t PT_THUNK_EXPECT[] = { 0xFF, 0x25 };   // jmp [rip+x]

typedef int (*PtUncaughtFn)();
static volatile LONG g_ptSkips = 0;

static int PeopleTraceUncaught(void* helper)
{
    const int n = ((PtUncaughtFn)(g_base + RVA_PT_UNCAUGHT))();
    if (n <= 0) return n;
    const LONG k = InterlockedIncrement(&g_ptSkips);
    if (k > 50 && (k % 100) != 0) return n;     // the first 50, then every 100th
    void* frames[40];
    const USHORT got = RtlCaptureStackBackTrace(1, 40, frames, nullptr);
    char rvas[40 * 20];
    int w = 0;
    const uintptr_t lo = g_base, hi = g_base + 0x5000000;
    for (USHORT i = 0; i < got && w < (int)sizeof(rvas) - 20; i++) {
        const uintptr_t a = (uintptr_t)frames[i];
        if (a >= lo && a < hi) w += snprintf(rvas + w, sizeof(rvas) - (size_t)w, " %llx", (unsigned long long)(a - lo));
        else w += snprintf(rvas + w, sizeof(rvas) - (size_t)w, " ?");
    }
    rvas[w] = 0;
    SYSTEMTIME st; GetLocalTime(&st);
    Log("[people] %02d:%02d:%02d.%03d !! a building change is unwinding past its SimEntityUpdateHelper (%d exception(s) "
        "in flight, #%ld): the people it took out of their states are NOT put back -- they stay stateless, and the game "
        "asserts at SimEntityUpdateHelper.cpp:297 when it next touches them. helper=%p stack(exe rva):%s\n",
        st.wHour, st.wMinute, st.wSecond, st.wMilliseconds, n, (long)k, helper, rvas);
    return n;
}

static void InstallPeopleTrace()
{
    if (!Readable((void*)(g_base + PT_EXPECT_AT), sizeof(PT_EXPECT)) ||
        memcmp((void*)(g_base + PT_EXPECT_AT), PT_EXPECT, sizeof(PT_EXPECT)) != 0 ||
        !Readable((void*)(g_base + RVA_PT_UNCAUGHT), sizeof(PT_THUNK_EXPECT)) ||
        memcmp((void*)(g_base + RVA_PT_UNCAUGHT), PT_THUNK_EXPECT, sizeof(PT_THUNK_EXPECT)) != 0) {
        Log("[people] NOT installed: SimEntityUpdateHelper's destructor (rva=%llx) is not build 35924's -- nothing patched\n",
            (unsigned long long)RVA_PT_SITE);
        return;
    }
    // near stub: jmp [rip+0] <wrapper>. rcx still holds the helper at the call.
    uint8_t* stub = NearAlloc(16);
    if (!stub) { Log("[people] NOT installed: no near page\n"); return; }
    const int64_t rel = (int64_t)(uintptr_t)stub - (int64_t)(g_base + RVA_PT_SITE + 5);
    if (rel < INT32_MIN || rel > INT32_MAX) { Log("[people] NOT installed: stub out of reach\n"); return; }
    static const uint8_t head[] = { 0xFF, 0x25, 0x00, 0x00, 0x00, 0x00 };
    memcpy(stub, head, sizeof(head));
    const uintptr_t wrap = (uintptr_t)&PeopleTraceUncaught;
    memcpy(stub + 6, &wrap, 8);
    FlushInstructionCache(GetCurrentProcess(), stub, 16);
    DWORD old = 0;
    if (!VirtualProtect((void*)(g_base + RVA_PT_SITE + 1), 4, PAGE_EXECUTE_READWRITE, &old)) {
        Log("[people] NOT installed: VirtualProtect failed -- nothing patched\n");
        return;
    }
    const int32_t r32 = (int32_t)rel;
    memcpy((void*)(g_base + RVA_PT_SITE + 1), &r32, 4);
    VirtualProtect((void*)(g_base + RVA_PT_SITE + 1), 4, old, &old);
    FlushInstructionCache(GetCurrentProcess(), (void*)(g_base + RVA_PT_SITE), 5);
    Log("[people] installed: SimEntityUpdateHelper destructor's uncaught_exceptions call rva=%llx -> near stub %p; "
        "a building change unwinding past it is logged here (\"[people] !!\")\n", (unsigned long long)RVA_PT_SITE, (void*)stub);
}
