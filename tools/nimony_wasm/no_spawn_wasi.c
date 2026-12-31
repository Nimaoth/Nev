// The compilers link Nim's osproc, but wasm32-wasi has no subprocesses.
#include <errno.h>
#include <stdlib.h>

int posix_spawn(int *pid, const char *path, const void *actions, const void *attr, char *const argv[], char *const envp[]) {
  return ENOSYS;
}

int posix_spawnp(int *pid, const char *path, const void *actions, const void *attr, char *const argv[], char *const envp[]) {
  return ENOSYS;
}

int posix_spawn_file_actions_init(void *a) { return 0; }
int posix_spawn_file_actions_destroy(void *a) { return 0; }
int posix_spawn_file_actions_addclose(void *a, int fd) { return 0; }
int posix_spawn_file_actions_adddup2(void *a, int fd, int newfd) { return 0; }
int posix_spawnattr_init(void *a) { return 0; }
int posix_spawnattr_destroy(void *a) { return 0; }
int posix_spawnattr_setflags(void *a, short flags) { return 0; }
int posix_spawnattr_setpgroup(void *a, int pgroup) { return 0; }
int posix_spawnattr_setsigmask(void *a, const void *mask) { return 0; }

int system(const char *command) {
  errno = ENOSYS;
  return command ? -1 : 0;
}

int waitpid(int pid, int *status, int options) {
  errno = ECHILD;
  return -1;
}
