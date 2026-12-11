#!/usr/bin/env python3
"""build-index.py: rebuild public/index.html from api/_clips.json.

A row is on the homepage only when its `unlisted` field says so:
  unlisted: true   → left out (add-clip / register-clip set this on new clips, including 52a0ada2)
  unlisted: false  → included
  field omitted    → left out, except fd6464de, which starts listed

The page also asks /api/gallery, which applies the same rule plus any switch flipped at /admin.
"""
import html, json, os, re
root = os.path.dirname(os.path.abspath(__file__))

def on_homepage(c):
    if c.get('unlisted') is True:
        return False
    if c.get('unlisted') is False:
        return True
    return c.get('slug') == 'fd6464de'

def dur(s):
    s = int(s or 0)
    return f'{s // 60}:{s % 60:02d}'

def load():
    path = os.path.join(root, 'api/_clips.json')
    if not os.path.exists(path):
        return []
    data = json.load(open(path))
    return data if isinstance(data, list) else []

def card(c):
    slug = c.get('slug') or ''
    if not re.fullmatch(r'[0-9a-f]{8}', slug):
        return ''
    title = html.escape(c.get('title') or 'Clip')
    created = html.escape(c.get('created') or '')
    tall = ' tall' if c.get('h', 9) > c.get('w', 16) else ''
    return (
        f'<a class="card{tall}" href="/{slug}">'
        f'<div class="thumb"><img src="/v/{slug}/poster.jpg" alt="" loading="lazy">'
        f'<span class="dur">{dur(c.get("secs"))}</span></div>'
        f'<div class="t">{title}</div><div class="d" data-d="{created}">{created}</div></a>'
    )

def main():
    clips = [c for c in load() if on_homepage(c)]
    clips.sort(key=lambda c: c.get('created') or '', reverse=True)
    cards = '\n'.join(card(c) for c in clips)
    n = len(clips)
    count = f'{n} video' if n == 1 else (f'{n} videos' if n else '')
    empty_hidden = '' if n == 0 else ' hidden'
    page = '''<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex, nofollow"><title>Jack's clips</title>
<link rel="icon" type="image/png" href="/jm-logo.png"><link rel="apple-touch-icon" href="/apple-touch-icon.png">
<link rel="preconnect" href="https://fonts.googleapis.com">
<link href="https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600&display=swap" rel="stylesheet">
<style>
  :root { --bg:#f6f5f2; --fg:#16161a; --muted:#6b6b73; --card:#ffffff; --line:#e4e2dc; }
  @media (prefers-color-scheme: dark) { :root { --bg:#0f0f11; --fg:#f2f2f3; --muted:#9a9aa3; --card:#18181b; --line:#2a2a2f; } }
  * { box-sizing:border-box; }
  body { margin:0; background:var(--bg); color:var(--fg); font-family:Inter, system-ui, sans-serif; -webkit-font-smoothing:antialiased; }
  main { max-width:1180px; margin:0 auto; padding:40px 16px 64px; }
  header { display:flex; align-items:center; gap:12px; margin-bottom:28px; }
  header img { width:36px; height:36px; border-radius:9px; }
  h1 { font-size:24px; font-weight:600; margin:0; letter-spacing:-.01em; }
  .count { color:var(--muted); font-size:14px; margin-left:auto; }
  .links { display:flex; gap:16px; }
  .links a { color:inherit; font-size:14px; font-weight:600; text-decoration:none; }
  .grid { display:grid; grid-template-columns:repeat(auto-fill, minmax(280px, 1fr)); gap:24px 20px; }
  .card { color:inherit; text-decoration:none; display:block; min-width:0; }
  .thumb { position:relative; aspect-ratio:16/9; border-radius:14px; overflow:hidden; background:#000; box-shadow:0 12px 34px -18px rgba(0,0,0,.4); }
  .tall .thumb img { object-fit:contain; }
  .thumb img { width:100%; height:100%; object-fit:cover; display:block; transition:transform .4s; }
  .card:hover .thumb img { transform:scale(1.03); }
  .dur { position:absolute; right:10px; bottom:10px; background:rgba(0,0,0,.72); color:#fff; font-size:12px; font-weight:600; padding:3px 8px; border-radius:999px; font-variant-numeric:tabular-nums; }
  .t { font-weight:600; font-size:16px; margin-top:12px; line-height:1.3; }
  .d { color:var(--muted); font-size:13px; margin-top:4px; }
  .empty { color:var(--muted); margin:48px 0 0; }
</style></head>
<body><main data-page="listed-gallery">
<header><img src="/jm-logo.png" alt=""><h1>Clips</h1><span class="count" id="count">__COUNT__</span><span class="links"><a id="adm" href="/admin" hidden>Edit homepage</a><a id="lib" href="/library" hidden>Library</a></span></header>
<div class="grid" id="grid">
__CARDS__
</div>
<p class="empty" id="empty"__EMPTY_HIDDEN__>Nothing on the homepage yet.</p>
</main>
<script>
const grid = document.getElementById('grid');
const dur = (s) => Math.floor(s / 60) + ':' + String(s % 60).padStart(2, '0');
const when = (v) => { try {
  const hasTime = String(v).includes('T'), t = new Date(hasTime ? v : v + 'T12:00:00');
  if (isNaN(t)) return '';
  const day = t.toLocaleDateString(undefined, { month: 'short', day: 'numeric', year: 'numeric' });
  return hasTime ? day + ' · ' + t.toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' }) : day;
} catch (e) { return ''; } };
document.querySelectorAll('[data-d]').forEach((e) => { const t = when(e.dataset.d || ''); if (t) e.textContent = t; });
let key = null;
try {
  const p = new URLSearchParams(location.search);
  key = p.get('key');
  if (key) localStorage.setItem('clipKey', key); else key = localStorage.getItem('clipKey');
  if (p.has('key')) { p.delete('key'); history.replaceState(null, '', location.pathname + (p.toString() ? '?' + p : '')); }
} catch (e) {}
if (key) {
  document.cookie = 'clipKey=' + encodeURIComponent(key) + '; Path=/; Max-Age=31536000; SameSite=Lax; Secure';
  document.getElementById('lib').hidden = false; document.getElementById('adm').hidden = false;
}
fetch('/api/gallery', { cache: 'no-store', headers: key ? { Authorization: 'Bearer ' + key } : {} }).then((r) => { if (!r.ok) throw new Error(); return r.json(); }).then((j) => {
  const clips = (j.clips || []).filter((c) => /^[0-9a-f]{8}$/.test(c.slug));
  grid.innerHTML = clips.map((c) => {
    const tall = c.h > c.w ? ' tall' : '';
    return '<a class="card' + tall + '" href="/' + c.slug + '"><div class="thumb"><img alt="" loading="lazy" src="/v/' + c.slug + '/poster.jpg"><span class="dur">' + dur(c.secs || 0) + '</span></div><div class="t"></div><div class="d">' + when(c.created || '') + '</div></a>';
  }).join('');
  grid.querySelectorAll('.t').forEach((el, i) => { el.textContent = clips[i].title || 'Clip'; });
  const n = clips.length;
  document.getElementById('count').textContent = n ? (n + (n === 1 ? ' video' : ' videos')) : '';
  document.getElementById('empty').hidden = n > 0;
}).catch(() => {
  if (grid.children.length) return;
  document.getElementById('empty').hidden = false;
  document.getElementById('empty').textContent = 'Couldn’t load the homepage.';
});
</script>
</body></html>'''
    page = page.replace('__CARDS__', cards).replace('__COUNT__', count).replace('__EMPTY_HIDDEN__', empty_hidden)
    open(os.path.join(root, 'public/index.html'), 'w').write(page)
    print(n, 'clips on the homepage')

if __name__ == '__main__':
    main()
