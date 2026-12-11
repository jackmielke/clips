#!/usr/bin/env python3
"""register-clip.py <slug> <title> <secs> <w> <h> <created-iso> — upsert a clip into api/_clips.json,
the private manifest the /library page reads (bundled into the function, never served as a file).

New rows set unlisted: true, so build-index.py leaves them off the homepage. Re-posting a slug
keeps the unlisted value already on that row. The direct link works either way. Turn a clip on
at /admin, or set unlisted to false on the row."""
import json, os, sys
path = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'api/_clips.json')
clips = json.load(open(path)) if os.path.exists(path) else []
slug, title, secs, w, h, created = sys.argv[1:7]
prev = next((c for c in clips if c['slug'] == slug), None)
clips = [c for c in clips if c['slug'] != slug]
row = {'slug': slug, 'title': title, 'secs': int(secs), 'w': int(w), 'h': int(h), 'created': created}
row['unlisted'] = bool(prev['unlisted']) if prev is not None and 'unlisted' in prev else True
clips.append(row)
json.dump(clips, open(path, 'w'), indent=1)
