// Screenshot links: /s/<slug> goes straight to the file in R2 (shot.sh uploads s/<slug>.png, or s/<slug>.mp4
// for a short region recording). Redirecting to the file keeps the link short and lets Slack, iMessage and
// browsers show the picture or play the video itself.
export default async function handler(req, res) {
  const slug = String(req.query.slug || '');
  const base = (process.env.CLIPS_MEDIA_URL || '').replace(/\/$/, '');
  if (!base || !/^[0-9a-f]{8}$/.test(slug)) return res.status(404).end();
  let ext = 'png', found = false;
  try {
    if ((await fetch(`${base}/s/${slug}.png`, { method: 'HEAD' })).ok) found = true;
    else if ((await fetch(`${base}/s/${slug}.mp4`, { method: 'HEAD' })).ok) { ext = 'mp4'; found = true; }
  } catch {}
  // A slug stays a png or a video for good, so a found redirect is cached forever; a miss (still uploading) isn't.
  res.setHeader('Cache-Control', found ? 'public, max-age=31536000, immutable' : 'no-store');
  res.redirect(308, `${base}/s/${slug}.${ext}`);
}
