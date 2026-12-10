# Dead Tide: floodwater shader demo

A flooded French Quarter street for Godot 4 (built and tested on 4.7.2, Forward+).
All geometry and textures are generated in code, so there are no assets to import.

## Run
1. Unzip, open Godot, choose **Import**, pick `project.godot`.
2. Press **F5**. Click the window to capture the mouse.

## Controls
| Key | Action |
|---|---|
| WASD / Shift | Wade / sprint (deeper water slows you; you leave wakes) |
| Left click | Shoot: ripples on water, blood and spores on infected |
| F | Molotov at the crosshair; lights an oil slick |
| Q / E | Lower / raise the tide (go high enough to submerge) |
| T | Automatic tidal surge |
| 1-4 | Calm, Choppy, Gale, Hurricane |
| R / H | Reset effects / hide HUD |

## What the water does (`shaders/water.gdshader`)
- Five-wave swell plus two scrolling noise normal maps
- Raindrop rings, bullet and wading ripples
- Depth-based murk and refraction (red light is absorbed first)
- Fresnel reflections, ray-marched in the shader for neon and fire
- Contact and crest foam
- Blood plumes with glowing Brine spores
- Oil sheen, spreading fire and fuel burn-off

Material settings such as `murk_color`, `turbidity`, `absorption` and `ssr_steps`
are in the shader's uniform list.

## Using it in the game
`demo.gd` feeds the shader its clock, wave set, ripples, splats and oil state.
`wave_height(x, z)` returns the same surface height on the CPU, for buoyancy.
If you edit the wave formula, change it in both places.

## Limits
- Visual prototype: floating crates are animated, not Jolt rigid bodies.
- No muffled audio, networking or pathfinding changes.
- Reflections only show what is on screen.
- Fixed caps: 48 ripples, 12 blood splats, 4 oil slicks.
- The "underwater" view is a simple tint.
- If it runs slowly, lower `ssr_steps` first, then the water mesh subdivisions.
