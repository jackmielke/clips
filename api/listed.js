import { isOwner } from './_auth.js';
import { validSlug } from './_titles.js';
import { loadClips } from './_clips.js';
import { clipIsUnlisted } from './_clipset.js';
import { readOverrides, setUnlisted } from './_listed.js';

// Owner only. GET: slugs actually on the homepage. POST {slug, listed}: set the same
// `unlisted` flag the uploader writes on a clip row. The link keeps working either way.
export default async function handler(req, res) {
  res.setHeader('Cache-Control', 'no-store');
  if (!isOwner(req)) return res.status(401).json({ error: 'unauthorized' });
  const overrides = await readOverrides();
  if (req.method === 'GET') {
    const clips = await loadClips();
    const listed = clips.filter((c) => !clipIsUnlisted(c, overrides.get(c.slug))).map((c) => c.slug);
    return res.status(200).json({ listed });
  }
  if (req.method !== 'POST') return res.status(405).end();
  const { slug, listed } = req.body || {};
  if (!validSlug(slug) || typeof listed !== 'boolean') return res.status(400).json({ error: 'bad input' });
  await setUnlisted(slug, !listed);
  res.status(200).json({ slug, listed, unlisted: !listed });
}
