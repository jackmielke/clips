import { get, put } from '@vercel/blob';
import { overridesFromStored } from './_clipset.js';

// Admin choices for the homepage flag, slug → unlisted. Missing file → no overrides,
// so each row's own `unlisted` field decides (and only fd6464de is listed when the field is absent).
const PATH = 'settings/homepage.json';

async function readStored() {
  const r = await get(PATH, { access: 'private', useCache: false });
  if (!r || r.statusCode !== 200) return null;
  return JSON.parse(await new Response(r.stream).text());
}

export async function readOverrides() {
  try {
    return overridesFromStored(await readStored());
  } catch {
    return overridesFromStored(null);
  }
}

export async function setUnlisted(slug, unlisted) {
  const map = await readOverrides();
  map.set(slug, unlisted);
  const obj = Object.fromEntries([...map].sort(([a], [b]) => a.localeCompare(b)));
  await put(PATH, JSON.stringify(obj), {
    access: 'private', allowOverwrite: true, addRandomSuffix: false, contentType: 'application/json',
  });
  return map;
}
