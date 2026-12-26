#include "ThreadStack.h"

#include <mach/thread_status.h>

// System code signs the return addresses it saves; the signature is in the high bits.
static uintptr_t address(uint64_t pointer) {
#if defined(__arm64__)
    return (uintptr_t)(pointer & 0x00007FFFFFFFFFFFULL);
#else
    return (uintptr_t)pointer;
#endif
}

size_t PcodeCopyThreadStack(thread_act_t thread, uintptr_t stackTop, uintptr_t *frames, size_t capacity) {
    if (capacity == 0 || thread_suspend(thread) != KERN_SUCCESS) return 0;
    size_t count = 0;
#if defined(__arm64__)
    arm_thread_state64_t state;
    mach_msg_type_number_t size = ARM_THREAD_STATE64_COUNT;
    kern_return_t result = thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, &size);
    uint64_t pc = result == KERN_SUCCESS ? arm_thread_state64_get_pc(state) : 0;
    uint64_t fp = result == KERN_SUCCESS ? arm_thread_state64_get_fp(state) : 0;
    uint64_t sp = result == KERN_SUCCESS ? arm_thread_state64_get_sp(state) : 0;
#else
    x86_thread_state64_t state;
    mach_msg_type_number_t size = x86_THREAD_STATE64_COUNT;
    kern_return_t result = thread_get_state(thread, x86_THREAD_STATE64, (thread_state_t)&state, &size);
    uint64_t pc = result == KERN_SUCCESS ? state.__rip : 0;
    uint64_t fp = result == KERN_SUCCESS ? state.__rbp : 0;
    uint64_t sp = result == KERN_SUCCESS ? state.__rsp : 0;
#endif
    if (result == KERN_SUCCESS) {
        frames[count++] = address(pc);
        // Each frame holds the caller's frame pointer, then the return address. Frames only
        // go up the stack, so anything else means the chain has ended or is broken.
        uintptr_t frame = address(fp);
        uintptr_t floor = address(sp);
        while (count < capacity && frame >= floor && frame % sizeof(uintptr_t) == 0
               && frame + 2 * sizeof(uintptr_t) <= stackTop) {
            const uintptr_t *slots = (const uintptr_t *)frame;
            uintptr_t returnAddress = address(slots[1]);
            if (returnAddress == 0) break;
            frames[count++] = returnAddress;
            floor = frame + 1;
            frame = address(slots[0]);
        }
    }
    thread_resume(thread);
    return count;
}
