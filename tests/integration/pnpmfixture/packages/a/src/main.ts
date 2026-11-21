// `nanoid` is this package's dependency, not the root's: it resolves only
// through `packages/a/node_modules`, a volume of its own.
import { nanoid } from 'nanoid';

export function makeId(): string {
  return nanoid();
}

// Planted on purpose: the suite asserts the server reports it.
const wrong: number = makeId();
console.log(wrong);
