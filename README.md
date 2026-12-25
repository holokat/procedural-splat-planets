# Procedural Splat Planets

Planets made entirely by code and drawn as millions of tiny splats, in your browser. The first one is Mars.

![A flight from orbit down to the rocks on the ground](docs/media/orbit-to-ground.webp)

No 3D models, no textures, no loading screens on the way down.

| | |
|---|---|
| ![Rocks on red ground](docs/media/ground.webp)<br>On the ground | ![A blue glow around the setting sun](docs/media/blue-sunset.webp)<br>Blue sunset |
| ![A huge flat volcano on the horizon](docs/media/olympus-mons.webp)<br>Olympus Mons | ![A canyon wall in haze](docs/media/valles-marineris.webp)<br>Valles Marineris |
| ![White ice at the pole](docs/media/north-pole.webp)<br>North pole | ![Mars from space](docs/media/orbit.webp)<br>Orbit |

## Run it

You need [Node 24](https://nodejs.org), desktop Chrome or Edge 157 or newer, and a strong graphics card (about 4 GB of its memory). Phones, Safari and Firefox don't work yet.

```bash
npm install
npm run dev
```

Then open http://localhost:5200.

## Controls

| Key | Does |
|---|---|
| Mouse | Look around |
| W A S D | Move (Space up, C down, Shift faster, wheel sets the speed) |
| 1 to 6 | Olympus Mons, Valles Marineris, Hellas, north pole, southern craters, blue sunset |
| O / R | Go to orbit / back to the start |
| F | Walk or fly |
| L + mouse | Drag the sun |

## How it works

A splat is a small, soft, coloured disc. A formula describes the planet's shape, and the graphics card turns it into splats as you move: big ones far away, tiny ones at your feet.

The big volcanoes, canyons, basins and dark regions sit roughly where the real ones do. Everything else is invented, so this is not a map.

To go deeper, read the [engine manual](docs/engine.md) and the [code map](AGENTS.md).

## Credits

- **[mote](https://github.com/3merillon/mote) by [3merillon](https://github.com/3merillon)** is the engine, and most of the code here. This project is a modified copy with its full history kept. See the original at [mote.gs](https://mote.gs).
- **mote's contributors:** [HYowshi](https://github.com/HYowshi), [diesdaas](https://github.com/diesdaas) and [gerrywastaken](https://github.com/gerrywastaken).
- **Upscaler:** [@pmndrs/upscaler](https://github.com/pmndrs/upscaler) by Dennis Smolek and AMD FidelityFX Super Resolution ([notices](src/gpu/LICENSE-pmndrs-upscaler.txt)).
- **Mars colours** started from measurements of a [Curiosity rover panorama](https://science.nasa.gov/photojournal/curiositys-first-360-degree-view-of-boxwork-patterns) (NASA/JPL-Caltech/MSSS). No NASA images are included.

New here: the Mars terrain, craters, dunes, rocks, dusty sky, blue sunsets and colour grading.

## License

[MIT](LICENSE)
