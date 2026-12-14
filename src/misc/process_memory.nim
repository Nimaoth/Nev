{.push gcsafe.}
{.push raises: [].}

{.emit: """
#include <stdint.h>
#if defined(__EMSCRIPTEN__)
#include <emscripten/heap.h>
static int64_t nev_process_memory_bytes(void) {
  return (int64_t)emscripten_get_heap_size();
}
#elif defined(_WIN32)
#include <windows.h>
#include <psapi.h>
static int64_t nev_process_memory_bytes(void) {
  PROCESS_MEMORY_COUNTERS counters;
  if (!K32GetProcessMemoryInfo(GetCurrentProcess(), &counters, sizeof(counters)))
    return -1;
  return (int64_t)counters.WorkingSetSize;
}
#elif defined(__linux__)
#include <stdio.h>
#include <unistd.h>
static int64_t nev_process_memory_bytes(void) {
  unsigned long long resident;
  FILE *file = fopen("/proc/self/statm", "r");
  if (!file) return -1;
  int fields = fscanf(file, "%*llu %llu", &resident);
  fclose(file);
  long page_size = sysconf(_SC_PAGESIZE);
  if (fields != 1 || page_size <= 0 ||
      resident > INT64_MAX / (uint64_t)page_size) return -1;
  return (int64_t)(resident * (uint64_t)page_size);
}
#elif defined(__APPLE__)
#include <mach/mach.h>
static int64_t nev_process_memory_bytes(void) {
  mach_task_basic_info_data_t info;
  mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
  if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO,
                (task_info_t)&info, &count) != KERN_SUCCESS) return -1;
  return (int64_t)info.resident_size;
}
#else
static int64_t nev_process_memory_bytes(void) { return -1; }
#endif
""".}

proc processMemoryBytesImpl(): int64 {.importc: "nev_process_memory_bytes", nodecl.}

proc processMemoryBytes*(): int64 =
  ## Resident bytes on desktop, or linear-memory capacity on Emscripten.
  ## Returns -1 if the measurement is unavailable.
  processMemoryBytesImpl()
