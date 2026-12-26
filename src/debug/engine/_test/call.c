// A console program the engine's tests debug: they call its functions from
// `cl_stop`, where nothing of them may be left once the program goes on. Its
// exit code, 0, is of what main kept in its registers and on its stack.

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#define KEPT __attribute__((noinline, no_sanitize("undefined")))

typedef struct {
  int x, y;
} point_t;

volatile int cl_count = 0;
char cl_text[] = "seven";
int *volatile cl_nowhere = 0;

KEPT int cl_stop(int kept) {
  cl_count++; // mark: call_stop
  return kept;
}

KEPT int cl_next(void) {
  cl_count += 10;
  return cl_count;
}

KEPT long long cl_sum(int a, double b, const char *text, float c, int fifth, double sixth, unsigned char last) {
  return a + (long long)(b * 2) + text[0] + (long long)(c * 4) + fifth * 1000 + (long long)(sixth * 8) + last;
}

KEPT double cl_half(double v) { return v / 2; }
KEPT float cl_third(float v) { return v / 3; }
KEPT short cl_minus(short v) { return (short)-v; }
KEPT const char *cl_after(const char *text, int n) { return text + n; }
KEPT void cl_set(int *to, int v) { *to = v; }
KEPT int cl_add_to(int v) { return cl_count += v; }

KEPT point_t cl_point(int v) {
  point_t p = {v, v};
  return p;
}

KEPT int cl_crash(int v) {
  *cl_nowhere = v;
  return v;
}

KEPT int cl_breaks(void) {
  __debugbreak();
  return 1;
}

KEPT int cl_spins(void) {
  while (cl_count >= 0) {
  }
  return 1;
}

KEPT int cl_waits(void) {
  Sleep(1300);
  return 1;
}

int (*cl_pointer)(void) = cl_next;

int main(void) {
  int total = 0;
  double scale = cl_half(1);
  for (int i = 0; i < 3; i++) {
    total += cl_stop(i + 1) * (int)(scale * 4);
  }
  total += cl_minus(12) + (int)cl_third(0) + (cl_pointer == cl_next ? 0 : 1);
  if (total == 77) {
    char at[4] = {0};
    cl_set(&total, (int)cl_sum(1, 2, cl_after(cl_text, 1), 3, 4, 5, 6) + cl_point(1).x + cl_add_to(1) + cl_crash(1) + cl_breaks() + cl_spins() + cl_waits() + at[0]);
  }
  return total; // mark: last
}
