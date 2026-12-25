import { PGlite } from './index.js';
import { pgcrypto } from './contrib/pgcrypto.js';
import { makeDemo } from './demo.js';
export const demo = await makeDemo(PGlite, pgcrypto, async (f) => (await fetch(new URL(f, import.meta.url))).text());
