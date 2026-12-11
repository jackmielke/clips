// Pure clip-list helpers. The homepage flag and the catalog live in Vercel Blob; this file
// only decides which clips merge together and which ones the homepage is allowed to show.

const SLUG = /^[0-9a-f]{8}$/;

export const EXTRA_CLIPS = [{
  slug: 'fd6464de',
  title: 'What Is the Radish Hub?',
  secs: 267,
  w: 1920,
  h: 1080,
  created: '2026-12-10',
}];

const num = (v, fallback) => (Number.isFinite(+v) ? +v : fallback);

export function normalizeClip(c, prev = {}) {
  if (!c || !SLUG.test(c.slug || '')) return null;
  const clip = {
    slug: c.slug,
    title: (typeof c.title === 'string' && c.title.trim()) || prev.title || 'Clip',
    secs: num(c.secs, prev.secs || 0),
    w: num(c.w, prev.w || 16),
    h: num(c.h, prev.h || 9),
    created: (typeof c.created === 'string' && c.created) || prev.created || '',
  };
  // Keep the uploader's per-row flag. A later copy wins when it sets the boolean;
  // a copy that omits it leaves the previous value alone.
  if (typeof c.unlisted === 'boolean') clip.unlisted = c.unlisted;
  else if (typeof prev.unlisted === 'boolean') clip.unlisted = prev.unlisted;
  return clip;
}

// Later groups win field by field, so a Mac manifest overrides the blob copy, which overrides the seed.
export function mergeClips(...groups) {
  const map = new Map();
  for (const group of groups) {
    for (const raw of group || []) {
      const prev = map.get(raw?.slug) || {};
      const clip = normalizeClip(raw, prev);
      if (clip) map.set(clip.slug, clip);
    }
  }
  return [...map.values()];
}

export function cleanSlugList(list) {
  return [...new Set((Array.isArray(list) ? list : []).filter((s) => typeof s === 'string' && SLUG.test(s)))];
}

// Homepage rule, shared with build-index.py:
//   unlisted: true  → hidden (what add-clip writes on a new row, including 52a0ada2)
//   unlisted: false → shown
//   field omitted   → hidden, except fd6464de, the one clip that starts listed
// `override` is the admin's saved unlisted boolean for this slug, if they have toggled it.
// That choice wins over the row so a later upload that still says unlisted:true doesn't undo it.
export function clipIsUnlisted(clip, override) {
  if (override === true || override === false) return override;
  if (clip?.unlisted === true) return true;
  if (clip?.unlisted === false) return false;
  return clip?.slug !== 'fd6464de';
}

// A missing blob (null) means no admin overrides yet. An object maps slug → unlisted.
// An older allowlist array (slugs that are shown) is still accepted.
export function overridesFromStored(stored) {
  const map = new Map();
  if (stored == null) return map;
  if (Array.isArray(stored)) {
    for (const slug of cleanSlugList(stored)) map.set(slug, false);
    return map;
  }
  if (typeof stored === 'object') {
    for (const [slug, unlisted] of Object.entries(stored)) {
      if (SLUG.test(slug) && typeof unlisted === 'boolean') map.set(slug, unlisted);
    }
  }
  return map;
}

export function clipsForHomepage(clips, overrides, priv) {
  const ov = overrides instanceof Map ? overrides : overridesFromStored(overrides);
  return clips
    .filter((c) => !priv.has(c.slug) && !clipIsUnlisted(c, ov.get(c.slug)))
    .sort((a, b) => (b.created || '').localeCompare(a.created || ''));
}
