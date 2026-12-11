import { hasSitePass, isOwner } from './_auth.js';
import { loadClips } from './_clips.js';
import { clipsForHomepage } from './_clipset.js';
import { readOverrides } from './_listed.js';
import { readTitle } from './_titles.js';
import { readPrivate } from './_visibility.js';

// The homepage grid. Password or owner key, same as the page itself. Only listed, non-private
// clips — never the rest of the library.
export default async function handler(req, res) {
  res.setHeader('Cache-Control', 'no-store');
  if (req.method !== 'GET') return res.status(405).end();
  const owner = isOwner(req);
  if (!owner && !(await hasSitePass(req))) return res.status(401).json({ error: 'unauthorized' });
  const [clips, overrides, priv] = await Promise.all([loadClips(), readOverrides(), readPrivate()]);
  const shown = clipsForHomepage(clips, overrides, priv);
  const out = await Promise.all(shown.map(async (c) => ({
    ...c,
    title: (await readTitle(c.slug)) || c.title,
  })));
  res.status(200).json({ clips: out });
}
