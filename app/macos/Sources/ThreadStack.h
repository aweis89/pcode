// Reads another thread's call stack from inside the process, for `StallMonitor`.

#import <mach/mach.h>
#import <stddef.h>
#import <stdint.h>

/// Suspends `thread` just long enough to copy its return addresses (innermost first) into
/// `frames`, and returns how many were written. `stackTop` is the high end of its stack.
///
/// C, not Swift: the thread may be suspended holding the allocator's or the Swift runtime's
/// lock, so nothing may allocate or call into either until it resumes.
size_t PcodeCopyThreadStack(thread_act_t thread, uintptr_t stackTop, uintptr_t *frames, size_t capacity);

/// The Swift runtime's demangler. The result is freed by the caller; null if `name` isn't Swift.
char *swift_demangle(const char *name, size_t length, char *buffer, size_t *bufferSize, uint32_t flags);
