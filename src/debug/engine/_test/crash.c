// The program the tests of `riptide attach PID --event HANDLE` crash
// (#876). Its arguments are the handles of two events it has inherited:
// its read through a null pointer signals the first and waits for the
// second, as Windows makes a program wait for the debugger that it
// starts, and then goes on unhandled. It waits in a vectored handler,
// before Windows looks for a debugger.
#include <stdio.h>
#include <stdlib.h>
#include <windows.h>

static HANDLE crashed, attached;

static LONG WINAPI wait_for_debugger(EXCEPTION_POINTERS *info) {
  if (info->ExceptionRecord->ExceptionCode != EXCEPTION_ACCESS_VIOLATION) return EXCEPTION_CONTINUE_SEARCH;
  SetEvent(crashed);
  if (WaitForSingleObject(attached, 60000) != WAIT_OBJECT_0) ExitProcess(3);
  return EXCEPTION_CONTINUE_SEARCH;
}

int main(int argc, char **argv) {
  if (argc != 3) return 2;
  crashed = (HANDLE)(ULONG_PTR)strtoul(argv[1], NULL, 10);
  attached = (HANDLE)(ULONG_PTR)strtoul(argv[2], NULL, 10);
  SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX);
  AddVectoredExceptionHandler(1, wait_for_debugger);
  volatile int *p = NULL;
  return *p; // mark: crash
}
