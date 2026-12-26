# GlassTrack

[![Latest release](https://img.shields.io/github/v/release/SkeletonDoctor/GlassTrack?label=release)](https://github.com/SkeletonDoctor/GlassTrack/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/SkeletonDoctor/GlassTrack/total)](https://github.com/SkeletonDoctor/GlassTrack/releases)
[![CI](https://github.com/SkeletonDoctor/GlassTrack/actions/workflows/ci.yml/badge.svg)](https://github.com/SkeletonDoctor/GlassTrack/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/github/license/SkeletonDoctor/GlassTrack)](LICENSE)

A native macOS app that turns footage into a solved camera for Blender, or into a dense point cloud you can film like a movie.
It runs [COLMAP](https://colmap.github.io) and FFmpeg in the background.

![The cinematic view: a point cloud of a computer-generated test city, breaking up into drifting points](docs/screenshots/cinematic.png)

## Download

Get the latest **[GlassTrack .dmg or .zip from Releases](https://github.com/SkeletonDoctor/GlassTrack/releases/latest)**.

**Requirements:** an Apple Silicon Mac (M1 or later) running macOS 26 Tahoe or newer.

You only download it once. From version 1.3 on, GlassTrack [updates itself](#updates) from this page.

### First launch
The app is not notarized by Apple, so macOS blocks it the first time you open it:
1. Drag **GlassTrack** into Applications, then open it. Dismiss the warning.
2. Go to **System Settings → Privacy & Security**. Scroll down and click **Open Anyway** next to GlassTrack.

Or, in Terminal:
```bash
xattr -dr com.apple.quarantine /Applications/GlassTrack.app
```

On first launch, GlassTrack checks for COLMAP, FFmpeg and Blender. It offers to install any that are missing through Homebrew. If you don't have Homebrew, it opens the official Homebrew installer in Terminal, which asks for your password once.

## Updates
GlassTrack checks this repository's [Releases](https://github.com/SkeletonDoctor/GlassTrack/releases) when it starts, and once a day while it stays open. When a newer version is out, an **Update available** pill appears in the sidebar. Click it to read the release notes, then **Install and Relaunch**. The app downloads the new version, swaps itself and reopens. A solve that was running picks up where it left off.

- **Check by hand:** GlassTrack menu → **Check for Updates…**
- **Turn the automatic check off:** Settings → General → Updates.
- **Skip a version:** the update window has a **Skip This Version** button.

Before installing, GlassTrack compares the download with the SHA-256 checksum GitHub lists for it, and checks that it is an intact copy of GlassTrack at the expected version. The app is not signed with an Apple developer certificate, so these checks rest on GitHub over HTTPS and not on a publisher signature.

Versions 1.2 and older don't have the updater. Download 1.3 or newer by hand once.

## Two modes
Drop in a video, photos or a folder of photos and choose what to make:

- **Camera track.** An animated camera that matches your footage, ready for 3D work.
- **Point cloud.** A dense, coloured 3D scan of the scene, with no camera and no footage in the result. A camera track can include one too.

Point clouds need the camera to move through the scene, and they come from what the camera can see. Sky and plain, untextured surfaces stay empty.

## Camera track
1. **Extract frames.** Video is decoded with hardware acceleration (AVFoundation). Variable-frame-rate, HDR and rotated phone footage is put onto an exact constant-frame-rate timeline, in SDR and upright. You choose every Nth frame or a target FPS, with optional downscaling and a frame cap. You can also drop a folder of photos.
2. **Mask people (optional).** Apple's on-device person segmentation hides actors and passers-by from tracking.
3. **Detect and match features.** COLMAP SIFT, then sequential matching (for video) or exhaustive matching (for photos).
4. **Solve the camera.** COLMAP's incremental `mapper` or its global mapper (GLOMAP). If less than 90% of frames solve, GlassTrack retries once with relaxed settings and keeps the better result.
5. **Build the Blender scene.** Blender runs headless and writes `<name>_track.blend` with:
   - an animated camera on the plate's frame numbers, with matching focal length and lens shift,
   - a coloured point cloud,
   - the plate as the camera background, with lens distortion set on the movie clip,
   - the scene's fps, resolution and frame range,
   - the detected ground plane levelled at z = 0, with a shadow catcher. Give a camera height to get the scene in real metres.
6. **Export for other apps.** After Effects (`.jsx`), FBX, Alembic and Nuke (`.nk` + `.chan`) camera files are written next to the `.blend`.

The main view switches between the 3D scene and your footage with the tracked points drawn on it. The filmstrip below shows every frame's error. While a solve runs you see the camera path and points appear, with progress and an ETA. Overall progress also shows on the Dock icon, and a notification tells you when a solve finishes while you're in another app. Tracks are saved between launches, and a solve interrupted by quitting resumes where it left off.
On first launch, missing tools are installed: Homebrew, then `colmap`, `ffmpeg` and optionally `blender`.

## Point cloud
GlassTrack solves the camera positions first, then compares frames on the GPU to find the depth of every pixel. It keeps the points that several frames agree on. No NVIDIA card is needed.

- **From photos:** drop or choose photos, or a folder of them. iPhone HEIC photos are converted for you. Take 20 to 60 overlapping photos while walking around the subject.
- **Build settings:** detail (640 to 1920 pixel depth maps), point limit, spacing, how many frames must agree, depth tolerance, how far to reach, stray point removal, and whether to skip sky and plain areas.
- **Clean up afterwards:** crop box, minimum agreeing frames and thinning. The full cloud is kept, so edits can be undone.
- **Files:** coloured PLY with normals, plus optional LAS, XYZ and a surface mesh (PLY and GLB).
- **Blender:** a `<name>_cloud.blend` with the cloud set to the ground plane and a **Cinematic** modifier that breaks it into drifting squares.

### Cinematic view
Finished clouds open as film: square points of mixed size, surfaces that dissolve into loose drifting points, lens blur, glow, a light that travels through the scene, and a colour grade. Start from a preset (Clean, Drift, Dissolve, Light, Night) and adjust from there.

- **Place the camera:** drag to orbit or look around, scroll to pan, pinch to zoom, or fly with W A S D and Q E. Type an exact position, pan, tilt, roll and lens in mm, or drag the camera on a map of the scene. Click the picture to focus.
- **Move it:** slide, push in, rise, pan, tilt, orbit, full turn, spiral, crane, dolly zoom, or a replay of the camera that filmed the original. Set the speed curve, add handheld shake, or keep the camera aimed at one point.
- **Custom path:** set a view, add a keyframe (**K**), set the next view. Keyframes hold position, angle, lens and focus, and can be dragged along the timeline. Any other move can be turned into keyframes.
- **Length:** click the time next to the timeline to make the shot anything from half a second to three minutes long.
- **Undo:** ⌘Z and ⇧⌘Z step through camera, keyframe, look and export changes.
- **Hold it upright:** Portrait turns the camera on its side, so you see more height instead of a slice of the wide picture.
- **Export:** 16:9, 4:3, 5:4, 1:1, 1.85:1, 2.39:1, their upright versions such as 9:16 and 4:5, or a custom size, at 1080p, 1440p or 4K. Save HEVC, H.264, ProRes 422 HQ, a PNG sequence or a single still. For HEVC and H.264 you can set the bit rate, and the expected file size is shown. Guides show thirds, centre and safe areas.

## Screenshots

**A finished track.** The solved camera path and point cloud, with the footage one click away.

![A finished camera track in 3D with the filmstrip timeline](docs/screenshots/results.png)

**Check the track against the picture.** Points are coloured by how well they fit.

![Footage with tracked points and their motion trails](docs/screenshots/footage.png)

**New point cloud.** All the settings sit beside your footage.

![Settings for a new point cloud](docs/screenshots/new-cloud.png)

## Build from source
You need Xcode 26 or newer.
```bash
./scripts/build_app.sh     # → build/GlassTrack.app (arm64)
```

## Releasing
Push a version tag. GitHub Actions builds the app, packages the `.zip` and `.dmg`, and publishes the release. Installed copies then offer the update.
```bash
git tag v1.6 && git push origin v1.6
```
To write the release notes yourself, create the release for the tag on GitHub first; the workflow then only attaches the files. The notes are what users see in the update window. To package locally instead, run `VERSION=1.6 ./scripts/package_release.sh`.

The updater installs the release asset whose name ends in `.zip`, and reads the version from the tag (`v1.6` → 1.6).

## Tests
```bash
./scripts/accuracy_test.sh   # solves tests/data/synthetic_dolly.mp4 and compares to ground truth
```
CI (GitHub Actions, macOS) builds the app and runs this test on every push.

## Headless / CLI
```bash
build/GlassTrack.app/Contents/MacOS/GlassTrack --cli shot.mp4 ~/Movies/GlassTrack balanced 2
build/GlassTrack.app/Contents/MacOS/GlassTrack --cli shot.mp4 ~/Movies/GlassTrack balanced 2 cloud detail=fine mesh las
build/GlassTrack.app/Contents/MacOS/GlassTrack --cloud-video <project folder> out.mp4 dissolve push 8   # preset, move, seconds
build/GlassTrack.app/Contents/MacOS/GlassTrack --check-update     # print installed and latest version
build/GlassTrack.app/Contents/MacOS/GlassTrack --install-update   # update the app in place
```

Each project folder holds `images/`, `database.db`, `sparse/`, `sparse_txt/`, `track_meta.json` and `import_colmap_track.py`.
To re-import by hand, run: `blender --python import_colmap_track.py`.

## License
GlassTrack is MIT licensed. COLMAP, FFmpeg and Blender are separate projects under their own licenses. They are installed on your machine and are not bundled with this app.
