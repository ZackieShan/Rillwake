# Rillwake

**GPU shallow water and wind for Godot 4.8** · [MIT](LICENSE) · [Download](https://github.com/ZackieShan/Rillwake/releases/latest) · [Integration guide](addons/regatta_water/README.md)

Give a stream an uneven bed, send a gust across a pond, or let a boat push water aside. Rillwake simulates depth and horizontal momentum on a grid. The surface shader and your gameplay code read the same water state.

![Waves travelling through Rillwake’s interactive tiled basin](docs/basin.webp)

## Living Water

Moving hulls shift water toward the bow. Foam lingers in eddies, and
fine flecks drift across ragged streaks. Rain ripples travel with the current. The surface bends reflections at the waterline
and focuses sunlight on shallow beds. Use the sediment control for shallow, silty streams. Both packages include a two-depth dam release test.
The [integration guide](addons/regatta_water/README.md#drawing-and-limits)
covers lighting controls and simulation limits.

## Try it in Godot

1. Download the **demo** from [Releases](https://github.com/ZackieShan/Rillwake/releases/latest) or clone this repository.
2. Open `project.godot` in **Godot 4.8** with Forward+ and press **F5**.
3. Click the water. Watch a wave spread out, reflect from the walls and bend the grid lines underneath it.

The demo creates its own geometry, lights and materials. You need a graphics device with compute shaders and RGBA32F storage and filtering. The Compatibility renderer cannot run the solver.

## Add it to a game

Extract the **add-on** ZIP at your project root, or copy [addons/regatta_water](addons/regatta_water) to `res://addons/regatta_water`. Keep that path so Godot can resolve the shaders. No editor plugin needs to be enabled.

Start with the [working basin scene](addons/regatta_water/demo.gd) and the [grid and parameter reference](addons/regatta_water/README.md).

| Component | What it does |
| --- | --- |
| [ShallowWater](addons/regatta_water/shallow_water.gd) | Steps a finite-volume GPU solver with wet and dry cells, bed friction, inlets, drains and hull pressure. |
| [RegattaWind](addons/regatta_water/regatta_wind.gd) | Provides travelling gusts, height-dependent wind and shelter near walls. |
| [RegattaSample](addons/regatta_water/regatta_sample.gd) | Queries depth, current, slope, foam and vorticity at a point in metres. |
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
