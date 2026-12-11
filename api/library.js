import { isOwner } from './_auth.js';
import { loadClips } from './_clips.js';
import { clipIsUnlisted } from './_clipset.js';
import { readOverrides } from './_listed.js';
import { readTitle } from './_titles.js';
import { readPrivate } from './_visibility.js';
import { readOrganize } from './_organize.js';

// Every clip, for the owner. The manifest is api/_clips.json (add-clip.sh) merged with the Blob
// catalog. `unlisted` on the row hides it from the homepage; `listed` is that switch flipped,
// separate from `private` (who can open the link).
export default async function handler(req, res) {
  if (!isOwner(req)) return res.status(401).json({ error: 'unauthorized' });
  const clips = await loadClips();
  const [priv, org, overrides] = await Promise.all([readPrivate(), readOrganize(), readOverrides()]);
  const list = await Promise.all(clips.map(async (c) => ({
    ...c,
    title: (await readTitle(c.slug)) || c.title,
    private: priv.has(c.slug),
    listed: !clipIsUnlisted(c, overrides.get(c.slug)),
    fav: !!org[c.slug]?.fav,
    tags: org[c.slug]?.tags || [],
  })));
  list.sort((a, b) => (b.created || '').localeCompare(a.created || ''));
  res.setHeader('Cache-Control', 'no-store');
  res.status(200).json({ clips: list });
}
