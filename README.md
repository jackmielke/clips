# Jack Clips

![Jack Clips: a floating record bar, a facecam bubble and a redrawn cursor over a recording](docs/hero.jpg)

A self-hosted Loom replacement for macOS. Record with the native Clips app (or Screen Studio), press Finish, and get a clean shareable link on your own Vercel. You get a player that starts at 1x, with one-tap speeds that show the time saved, your cursor and click rings redrawn, a rounded facecam, an AI summary, chapters and transcript, titles you can edit, and a private library. The same menu bar app also does one-key screenshots with share links.

**See it live:**
- **[jack-clips.vercel.app](https://jack-clips.vercel.app)**: the homepage (password gated). It shows only the clips turned on at `/admin`. Every other clip still opens from its own link.
- **[What Is the Radish Hub?](https://jack-clips.vercel.app/fd6464de)**: a real clip, on the homepage, to see the player for yourself

## How it works

![Record, countdown, record, Finish, link ready](docs/flow.gif)

1. **Record.** Click Record on the floating bar or press ⌥⇧R anywhere. Pick your display, camera, mic and computer audio first if you want.
2. **Talk.** A 3-2-1 countdown, then you're live. ⌥⇧P pauses (paused stretches are cut from every track), and you can start over or discard.
3. **Finish.** The clip renders and uploads in the background, and the link is on your clipboard. Name it right in the bar, or let the AI title it.

![The four states of the record bar](docs/bar.jpg)

## The player

![A Jack Clips share page: video, speed picker with time saved, reactions and timestamped comments](docs/player.jpg)

Every link opens a clean page: the video starts at 1x (a speed you pick is remembered) and shows how long it takes to watch at each speed, the cursor and clicks are redrawn so they're easy to follow, and viewers can react and leave comments pinned to a moment in the video. Summary and Transcript tabs come from the AI pass (below). Keyboard: space plays and pauses, arrows skip 5 seconds, `<` and `>` change speed.

## Screenshots on the Mac

![⌥⇧S opens the picker, the shot lands on your clipboard and gets its own link](docs/screenshots.jpg)

The Clips menu bar app is also a screenshot tool. Press **⌥⇧S** (or `open clips://shot`, or use the menu bar icon) and the screen dims: drag a region, or press Space and click a window (Apple's window picker). Esc cancels.

**Right-drag instead to record that box as a short video.** A red frame marks what's being recorded (it isn't in the video) and a little Stop pill sits under it. Stop with the pill, a right-click anywhere, or ⌥⇧S again. The mp4 (screen and cursor, no audio, up to 10 minutes) lands in `~/Pictures/Clips/`, the file goes on your clipboard so pasting attaches it, and it gets an `/s/<slug>` link just like a screenshot (`s/<slug>.mp4` in R2).

- The image goes straight to your **clipboard**, so you can paste it into Slack, Messages or a doc right away.
- It's saved to `~/Pictures/Clips/`, and a little preview card shows up in the corner. Drag the thumbnail into any app.
- **Mark up** opens an editor with a pen, arrows, circles, boxes, text and six colors. Saving re-uploads to the **same link**, so anything you already shared updates.
- **Copy link** gives you `https://<origin>/s/<slug>`, a short link to the image. `shot.sh` uploads it to R2 as `s/<slug>.png`, and `api/shot.js` redirects to it. No Vercel deploy per shot.
- **All** opens a gallery of every screenshot with its link.

Needs R2 (see Video storage below).

## The scripts

- **render.py** rebuilds a Screen Studio project from its raw tracks (`*.screenstudio/recording/`): screen, a redrawn cursor with click rings (from `mousemoves-0.json` / `mouseclicks-0.json`), a rounded facecam in the bottom right, and mic + system audio. It works even when Screen Studio's own export is blocked.
- **add-clip.sh** publishes one faststart mp4 (copied as-is from render.py, encoded once otherwise), builds a player page, deploys to Vercel and prints `https://<origin>/<slug>`.
- **post-latest.sh "Title"** does both for the newest Screen Studio recording.

Pages are `noindex`, and slugs are random.

## Owner editing
`/<slug>` is served by `api/page.js`, which swaps in a title stored in a private Vercel Blob store. Open any clip once with `?key=<ADMIN_KEY>` and that browser can click the title to rename it.

## Setup
```bash
npm i
vercel link
vercel blob create-store clips-meta --access private --yes
vercel env add ADMIN_KEY production   # any long random string; keep a copy in .adminkey
export CLIPS_ORIGIN=https://your-project.vercel.app   # used for link previews
./post-latest.sh "My first clip"
```
Needs macOS, ffmpeg (with VideoToolbox), Python 3, Node, and the Vercel CLI. The Mac app expects the repo at `~/dev/clips` (`AppModel.repo`). Swap `public/jm-logo.png` for your own favicon.

## AI title, summary and transcript
Like Loom: every clip page gets a Summary tab (a short summary, key points and clickable chapters) and a Transcript tab (search, copy, every line seeks the video and the current line follows playback). `ai-clip.py <slug>` makes it on the Mac: whisper.cpp transcribes the audio locally (`brew install whisper-cpp`; the speech model downloads once to `~/.cache/clips`), then Claude writes the title, summary and chapters (Anthropic SDK with an API key, else the `claude` CLI). It is saved privately in Vercel Blob through `POST /api/ai` with `.adminkey`, and private clips keep their transcript private. A clip that was never renamed and still has its default name ("Recording · ...") gets the AI title, which you can still click to edit; a title you picked is never replaced. `add-clip.sh` runs it in the background after each post (log in `.ai.log`, `SKIP_AI=1` turns it off), and `./ai-clip.py --all --deploy` backfills older clips (`--force` redoes ones that have it, `--dry` only prints).

## Password gate
`middleware.js` locks the home page behind one shared password: `fun` unless `SITE_PASSWORD` is set in Vercel. The gallery shows only clips with “show on homepage” turned on. Share links (`/<slug>`, `/v/...`, posters) stay open whether or not a clip is on the homepage. Without the password the home page shows the featured teaser plus clips that browser has opened before (`public/seen.js` remembers them). Clips listed in `featured.js` show above the password box for everyone. A right answer is remembered for a year, and the owner key (`?key=` or the clipKey cookie) skips it.

## Homepage
Each clip row in `api/_clips.json` has an `unlisted` boolean. `build-index.py` and the live gallery both leave a row off the homepage when `unlisted` is `true` (that is what a new upload sets, including `52a0ada2`). Set `unlisted` to `false` to show it. A row with no `unlisted` field stays off too, except `fd6464de`, which is the one clip listed to start. The direct link, video, and poster still work.

`/admin` lists every clip (title, id, thumbnail, date) with a homepage switch. It uses the same owner key as the library: open `/admin?key=<ADMIN_KEY>` once. No new env var. The switch stores that same `unlisted` flag in the private Blob file `settings/homepage.json`, so a later upload that still says `unlisted: true` does not undo a clip you turned on.

## Library
`/library` lists every clip for whoever holds the key (same `?key=` sign-in). The list comes from `api/_clips.json`, which `add-clip.sh` updates and which is bundled into the function, so it is never served as a public file. It is gitignored like the clips themselves.

## Mac app (`mac/`)
A native recorder: a floating dark-glass bar (display, camera, mic and computer-audio toggles, Record), a live camera bubble you can drag, and a 3-2-1 countdown. Finish posts the clip and copies the link; the done bar lets you rename the clip (uses `.adminkey`) and copy the link again, and the menu bar icon's right-click menu has Copy Last Link. Pause leaves the paused stretch out of the clip on every track. ⌥⇧R toggles recording and ⌥⇧P pauses or resumes from anywhere, and `open clips://toggle|start|stop|pause` does the same from scripts.

It writes the Screen Studio folder layout to `~/Movies/Clips/`, so `render.py` handles both recorders. Build with `mac/build.sh` (installs to /Applications). It needs Screen Recording permission added with the + button in System Settings.

## Video storage (Cloudflare R2)
Vercel's free plan caps a deploy at 100 MB, and every deploy used to carry every video. With R2 set up, videos go to a bucket once and only small pages and posters are deployed; `/v/...` requests that aren't in the deploy are redirected to the bucket (`api/media.js`).
1. In Cloudflare: R2, create a bucket, turn on its Public Development URL, and create an R2 API token with Object Read & Write on that bucket.
2. Put the values in `.env.r2` (gitignored): `R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, `R2_BUCKET`, `R2_PUBLIC_URL`.
3. In the bucket's Settings, CORS Policy, add `[{"AllowedOrigins":["*"],"AllowedMethods":["GET","HEAD"],"AllowedHeaders":["*"],"ExposeHeaders":["Content-Length","Content-Range"],"MaxAgeSeconds":86400}]` (an Object Read & Write token can't set it).
4. Run `./setup-r2.sh` once. It sets CORS, adds `CLIPS_MEDIA_URL` to Vercel, moves existing videos to R2 (local copies go to `media/`), and redeploys. From then on `add-clip.sh` offloads each new clip itself.
