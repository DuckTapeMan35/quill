// Linked into the run tests, to check that values cross into C as C passes them
#include <stdbool.h>

typedef struct Color {
  unsigned char r, g, b, a;
} Color;
typedef struct Vec2 {
  float x, y;
} Vec2;
typedef struct Vec3 {
  float x, y, z;
} Vec3;
typedef struct Rect {
  float x, y, width, height;
} Rect;
typedef struct Pair {
  long first, second;
} Pair;
typedef struct Mixed {
  int count;
  float scale;
} Mixed;
typedef struct Measure {
  double length;
  long count;
} Measure;
typedef struct Tiny {
  unsigned char a, b, c;
} Tiny;
typedef struct Big {
  long values[4];
  double weight;
} Big;
typedef struct Nested {
  Vec2 at;
  Color color;
} Nested;

// Another name for a struct, which Quill has as an alias
typedef Vec2 Point;

Color abi_brighter(Color c, unsigned char by);
Vec2 abi_scaled(Vec2 v, float k);
Vec3 abi_cross(Vec3 a, Vec3 b);
Rect abi_grown(Rect r, float by);
Pair abi_swapped(Pair p);
Mixed abi_doubled(Mixed m);
Measure abi_longer(Measure m, double by);
Tiny abi_rotated(Tiny t);
Big abi_summed(Big b, int k);
Nested abi_moved(Nested n, Vec2 by);
long abi_four_pairs(Pair a, Pair b, Pair c, Pair d);
bool abi_is_even(int n);
int abi_from_bool(bool b);
short abi_negated(short s);
// Writing the result takes a register, so four `long`s leave one, and the
// `Pair` goes in memory
Big abi_from_longs(long a, long b, long c, long d, Pair p);
Point abi_mirrored(Point p);

typedef union Either {
  int whole;
  float part;
} Either;
// Floats only, so it's passed in an SSE register
typedef union Number {
  float f;
  float g;
} Number;
// An integer and a float in the first eightbyte, a float alone in the second
typedef union Wide {
  long l;
  float f[3];
} Wide;
float abi_number(Number n);
Wide abi_widened(Wide w);
Number abi_number_of(float f);

// What can't be brought in yet, for the error tests
typedef struct Flags {
  unsigned ready : 1;
  unsigned done : 1;
} Flags;
int abi_either(Either e);
int abi_flags(Flags f);
