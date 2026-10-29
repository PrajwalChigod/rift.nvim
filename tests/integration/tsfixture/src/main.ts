import { nanoid } from 'nanoid';

// Exercised by the definition and hover cases.
export function greet(name: string): string {
  return `hello ${name.toUpperCase()}`;
}

export function makeId(): string {
  return nanoid();
}

// Planted on purpose: the suite asserts the server reports it.
const wrong: number = greet('rift');
console.log(wrong, makeId());
