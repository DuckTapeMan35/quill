#include "abi.h"

Color abi_brighter(Color c, unsigned char by) {
  return (Color){c.r + by, c.g + by, c.b + by, c.a};
}
Vec2 abi_scaled(Vec2 v, float k) { return (Vec2){v.x * k, v.y * k}; }
Vec3 abi_cross(Vec3 a, Vec3 b) {
  return (Vec3){a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z,
                a.x * b.y - a.y * b.x};
}
Rect abi_grown(Rect r, float by) {
  return (Rect){r.x - by, r.y - by, r.width + 2 * by, r.height + 2 * by};
}
Pair abi_swapped(Pair p) { return (Pair){p.second, p.first}; }
Mixed abi_doubled(Mixed m) { return (Mixed){m.count * 2, m.scale * 2}; }
Measure abi_longer(Measure m, double by) {
  return (Measure){m.length + by, m.count + 1};
}
Tiny abi_rotated(Tiny t) { return (Tiny){t.b, t.c, t.a}; }
Big abi_summed(Big b, int k) {
  Big r = b;
  for (int i = 0; i < 4; i++)
    r.values[i] += k;
  r.weight = b.weight * k;
  return r;
}
Nested abi_moved(Nested n, Vec2 by) {
  return (Nested){{n.at.x + by.x, n.at.y + by.y}, n.color};
}
long abi_four_pairs(Pair a, Pair b, Pair c, Pair d) {
  return a.first + b.second * 10 + c.first * 100 + d.second * 1000;
}
bool abi_is_even(int n) { return n % 2 == 0; }
int abi_from_bool(bool b) { return b ? 7 : 3; }
short abi_negated(short s) { return -s; }
Big abi_from_longs(long a, long b, long c, long d, Pair p) {
  return (Big){{a, b, c, d + p.first * p.second}, 0.5};
}
Point abi_mirrored(Point p) { return (Point){p.y, p.x}; }
int abi_either(Either e) { return e.whole; }
float abi_number(Number n) { return n.g * 2.0f; }
Wide abi_widened(Wide w) {
  w.f[2] += 1.0f;
  w.f[0] += 2.0f;
  return w;
}
Number abi_number_of(float f) {
  Number n;
  n.f = f + 1.0f;
  return n;
}
int abi_flags(Flags f) { return f.ready + f.done; }
