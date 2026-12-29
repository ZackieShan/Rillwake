# Rillwake

**GPU shallow water and wind for Godot 4.8** · [MIT](LICENSE) · [Current source](https://github.com/ZackieShan/Rillwake/archive/refs/heads/main.zip) · [Tagged releases](https://github.com/ZackieShan/Rillwake/releases) · [Integration guide](addons/regatta_water/README.md)

Give a stream an uneven bed, send a gust across a pond, or let a boat push water aside. Rillwake simulates depth and horizontal momentum on a grid. The surface shader and your gameplay code read the same water state.

[![A crest of fine white foam spreads across the tile grid in the Rillwake demo](docs/impact.jpg)](docs/impact.gif)

[Watch the impact](docs/impact.gif) · [See the whole basin in motion](docs/basin.webp) · [Browse 4K screenshots](#basin-screenshots)

## How long does a swirl last?

In the [vortex test](addons/regatta_water/check.gd), we spin a patch of water and measure how much kinetic energy remains two seconds later. On a Radeon 8060S, second-order reconstruction retained **80%** of the initial energy. First-order reconstruction retained **20%** under the same conditions. Eddy lifetimes in a game depend on the bed, grid spacing and flow.

[Watch a stone dam open in Rainy Day Regatta Club and read the devlog](https://zackieshan.itch.io/rainy-day-regatta-club/devlog/1934594/i-got-my-boat-stuck-on-purpose-rillwake-and-rainy-day-regatta-club-v150).

The current source also transports temperature and dye, reports pressure and Froude number, and reduces ghosting around objects above the water. **Upgrading an existing game?** Set the fourth channel of the auxiliary map to the incoming water temperature in °C. Leaving it at zero feeds the simulation water at 0 °C. See the [map layout and integration notes](addons/regatta_water/README.md#integrate-a-simulation).

## Living Water

| Two waves meeting | Rain in reflected light |
| --- | --- |
| ![Two bursts of clicks send wave fronts through each other above the tiled floor](docs/crossing.gif) | ![Rain rings drift through the bright reflection as a wave crosses the basin](docs/rain.gif) |
| Follow the grout lines as the crests pass. Refraction makes the straight lines appear to bend. | Watch the small rings travel with the current and break up the reflection. |

Moving hulls shift water toward the bow. Foam lingers in eddies, and fine flecks drift across ragged streaks. Sunlight focuses on shallow beds. The [integration guide](addons/regatta_water/README.md#drawing-and-limits) covers lighting, sediment and simulation limits.

## Try it in Godot

1. Download the **demo** from [Releases](https://github.com/ZackieShan/Rillwake/releases/latest) or clone this repository.
2. Open `project.godot` in **Godot 4.8** with Forward+ and press **F5**.
3. Click the water. Watch a wave spread out, reflect from the walls and bend the grid lines underneath it.

The demo creates its own geometry, lights and materials. You need a graphics device with compute shaders and RGBA32F storage and filtering. The Compatibility renderer cannot run the solver.

### Basin screenshots

[Full basin](docs/basin.jpg) · [Foam at the crest](docs/impact.jpg) · [Crossing waves](docs/crossing.jpg) · [Rain ripples](docs/rain.jpg)

Captured in Godot 4.8 at 3840 × 2160 with the [demo scene](addons/regatta_water/demo.tscn) on the main branch. The full view uses the starting camera. The close-ups move the camera and use the same impulses as clicking the water. To reproduce the foamy crest, click several times in quick succession along a short line.

## Add it to a game

Extract the **add-on** ZIP at your project root, or copy [addons/regatta_water](addons/regatta_water) to `res://addons/regatta_water`. Keep that path so Godot can resolve the shaders. No editor plugin needs to be enabled.

Start with the [working basin scene](addons/regatta_water/demo.gd) and the [grid and parameter reference](addons/regatta_water/README.md).

| Component | What it does |
| --- | --- |
| [ShallowWater](addons/regatta_water/shallow_water.gd) | Steps a finite-volume GPU solver with wet and dry cells, bed friction, inlets, drains and hull pressure. |
| [RegattaWind](addons/regatta_water/regatta_wind.gd) | Provides travelling gusts, height-dependent wind and shelter near walls. |
| [RegattaSample](addons/regatta_water/regatta_sample.gd) | Queries depth, current, slope, foam, vorticity, pressure and Froude number at a point. |
| [RegattaSurface](addons/regatta_water/regatta_surface.gd) | Builds a tiled mesh with refraction, screen-space reflections, flow-driven ripples and rain rings. |

### Where it fits

Rillwake is designed for shallow flows such as streams, tanks and flooded terrain. It averages velocity over depth. Overturning waves, underwater circulation and individual droplets are outside its scope. Local reflections depend on visible opaque geometry. Each simulation batch reads the full grid back from the GPU, so profile your intended grid size on your target hardware.

## Run the checks

From the project root, import once and run the full suite with a display and a supported GPU.

```sh
godot --headless --import
godot --disable-render-loop -s addons/regatta_water/check.gd
```

For CPU-only wind and sampling checks, run `godot --headless -s addons/regatta_water/check.gd -- wind-only` after import. The [test suite](addons/regatta_water/check.gd) covers wave speed, volume conservation, wetting, shear, wind stress and more.

## Contribute

Bug reports and pull requests are welcome. Include your Godot version, GPU, renderer and a minimal reproduction. For solver changes, include the grid spacing, timestep and a regression check when possible.

## License

[MIT](LICENSE). You can use, modify and redistribute Rillwake in commercial and open-source games. Keep the license notice with copies of the software.
