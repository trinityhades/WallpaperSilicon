# Status

What Wallpaper Silicon can and cannot do today. Wallpaper Engine has a very large feature set, so expect some scenes to look different from Windows.

## Scenes

Working:

- Layers with cover, fit, zoom, horizontal and vertical position, tint, masks and the normal, additive, multiply and screen blend modes
- Translated multipass effects, including effects that keep earlier frames
- Puppet animation, camera parallax, X-ray and magnifier effects
- Text, clocks and many scene scripts
- Sprite particles, trails, refraction and emitters that follow the pointer
- Point, spot and directional lights on flat image layers
- The current song from Music or Spotify, with its cover when Music plays it
- Bloom at standard dynamic range
- Audio visualizers and audio-driven particles, once **Settings › Playback › React to the sound on this Mac** is on

Approximate:

- Turbulence, attraction, vortex, `ropetrail`, `boids` and `remapvalue`, so single particles take different paths
- Physics-driven puppets

Missing:

- HDR bloom. **HDR highlights** brightens the finished picture of any wallpaper instead
- Tube lights, shadows, and lights on normal maps, 3D models and particles
- Covers of songs played in Spotify
- Particles tumbling around the x and y axes
- Audio-driven emission for particles spawned by other particles

A scene's preview lists the unsupported features it uses.

## Web wallpapers and presets

- Web wallpapers receive their author's settings and, once the sound setting above is on, the sound spectrum
- A preset plays the wallpaper it was made for with the preset's settings. The app downloads that wallpaper when it is missing
- Web wallpapers have no controls yet for changing their settings, and get no song titles or covers

## Not checked yet

- Several displays at the same time
- VoiceOver
- A Steam account that does not own Wallpaper Engine
- Cancelling a large download partway through
- Side-by-side comparison with frames captured from Wallpaper Engine

## Before a notarized release

- Turn on the App Sandbox for the shader compiler service. It already runs in its own process with time and resource limits.
- Sign and notarize the app
- Review the privacy policy and trademarks
- Record performance and energy use on a base M1
