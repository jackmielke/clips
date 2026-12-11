import { hasSitePass, isOwner } from './_auth.js';
import { loadClips } from './_clips.js';
import { clipIsUnlisted } from './_clipset.js';
import { readOverrides } from './_listed.js';
import { readTitle } from './_titles.js';
import { readPrivate } from './_visibility.js';

// Renames for clips the homepage is showing, so a title edited after deploy shows up there.
// Listed clips only: this must not hand out the rest of the library.
export default async function handler(req, res) {
  res.setHeader('Cache-Control', 'no-store');
  const owner = isOwner(req);
  if (!owner && !(await hasSitePass(req))) return res.status(401).json({ error: 'unauthorized' });
  const [clips, overrides, priv] = await Promise.all([loadClips(), readOverrides(), readPrivate()]);
  const titles = {};
  await Promise.all(clips.filter((c) => !clipIsUnlisted(c, overrides.get(c.slug)) && !priv.has(c.slug)).map(async (c) => {
    const t = await readTitle(c.slug);
    if (t) titles[c.slug] = t;
  }));
  res.status(200).json({ titles });
}
