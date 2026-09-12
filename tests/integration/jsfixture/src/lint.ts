// A file tsc is happy with and biome is not.
//
// `a == b` between two strings is valid TypeScript, so the checker reports
// nothing here, while biome's `lint/suspicious/noDoubleEquals` fires with no
// configuration at all. That separation is the point: the suite asserts each
// server reports its own findings and neither swallows the other's.
export function compare(a: string, b: string): boolean {
  return a == b;
}
