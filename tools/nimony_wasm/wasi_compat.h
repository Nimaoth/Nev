// Force-included when building the compilers for wasm32-wasi. Nim's syncio
// clears the close-on-exec flag with ioctl, which wasi-libc declares without
// these request codes, and osproc needs siginfo_t from sys/wait.h even though
// the tools never spawn processes.
#ifndef FIOCLEX
#define FIOCLEX 0x5451
#endif
#ifndef FIONCLEX
#define FIONCLEX 0x5450
#endif

#include <signal.h>
#include <errno.h>
static inline int sigemptyset(void *set) { (void)set; return 0; }
static inline int pipe(int fds[2]) { (void)fds; errno = ENOSYS; return -1; }
#ifndef NEV_WASI_SIGINFO
#define NEV_WASI_SIGINFO
typedef struct {
  int si_signo;
  int si_errno;
  int si_code;
} siginfo_t;
#endif
