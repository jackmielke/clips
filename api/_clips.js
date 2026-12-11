import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { get, put } from '@vercel/blob';
import { EXTRA_CLIPS, mergeClips } from './_clipset.js';

// add-clip.sh writes api/_clips.json on the Mac (gitignored, bundled into these functions).
// A copy also lives in private Blob so a deploy from git, which doesn't have that file, still
// knows every clip. New uploads land in the file first and are merged in on the next request.
const PATH = 'settings/catalog.json';

export function readLocalClips() {
  try {
    const data = JSON.parse(readFileSync(join(process.cwd(), 'api/_clips.json'), 'utf8'));
    return Array.isArray(data) ? data : [];
  } catch {
    return [];
  }
}

async function readCatalog() {
  try {
    const r = await get(PATH, { access: 'private', useCache: false });
    if (!r || r.statusCode !== 200) return [];
    const data = JSON.parse(await new Response(r.stream).text());
    return Array.isArray(data) ? data : [];
  } catch {
    return [];
  }
}

async function writeCatalog(clips) {
  await put(PATH, JSON.stringify(clips), {
    access: 'private', allowOverwrite: true, addRandomSuffix: false, contentType: 'application/json',
  });
}

export async function loadClips() {
  const local = readLocalClips();
  const remote = await readCatalog();
  const clips = mergeClips(EXTRA_CLIPS, remote, local);
  const remoteSlugs = new Set(remote.map((c) => c.slug));
  const localHasNew = local.some((c) => c?.slug && !remoteSlugs.has(c.slug));
  // Persist the seed when Blob has nothing yet, and persist new Mac uploads. Never replace a
  // fuller catalog with a shorter one.
  if ((remote.length === 0 || localHasNew) && clips.length >= remote.length) {
    await writeCatalog(clips).catch(() => {});
  }
  return clips;
}
