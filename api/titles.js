import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { hasSitePass, isOwner } from './_auth.js';
import { readTitle } from './_titles.js';
import { readPrivate } from './_visibility.js';

// The current title of every public clip, so the home page (built once at deploy) shows renames right
// away. Only for browsers that passed the home page password, or the owner, so it never lists clips to strangers.
export default async function handler(req, res) {
  res.setHeader('Cache-Control', 'no-store');
  const owner = isOwner(req);
  if (!owner && !(await hasSitePass(req))) return res.status(401).json({ error: 'unauthorized' });
  let clips = [];
  try { clips = JSON.parse(readFileSync(join(process.cwd(), 'api/_clips.json'), 'utf8')); } catch {}
  const priv = owner ? new Set() : await readPrivate();
  const titles = {};
  await Promise.all(clips.filter((c) => !priv.has(c.slug)).map(async (c) => {
    const t = await readTitle(c.slug);
    if (t) titles[c.slug] = t;
  }));
  res.status(200).json({ titles });
}
