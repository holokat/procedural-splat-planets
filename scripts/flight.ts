/**
 * WHY: the moving picture at the top of the README, one flight from orbit to the ground. Each frame waits until its ground
 * is fine enough, so the flight looks the same on a slow card. Usage:
 *   node scripts/flight.ts scratch/flight 72
 *   img2webp -loop 0 -lossy -q 70 -d 66 scratch/flight/*.png -o docs/media/orbit-to-ground.webp
 */
import * as fs from 'node:fs';
import { openPage, ready } from './chrome.ts';
import { serve } from './serve.ts';

const [folder = 'scratch/flight', count = '72'] = process.argv.slice(2);
const FRAMES = Number(count);
const FARTHEST = 7.5e6;     // metres up, in the first frame
fs.mkdirSync(folder, { recursive: true });
const server = await serve();
try {
    const page = await openPage(server.url, { width: 960, height: 540 });
    try {
        await ready(page);
        // Where the walk begins, and the way it looks: the flight ends there.
        await page.evaluate(`(() => {
            for (const id of ['panel', 'rate']) document.getElementById(id).style.visibility = 'hidden';
            const c = mote.camera;
            window.end = { eye: [...c.eye], up: [...c.up], heading: [...c.heading], pitch: c.pitch };
        })()`);
        for (let i = 0; i < FRAMES; i++) {
            const t = i / (FRAMES - 1);
            await page.evaluate(`(async () => {
                const { eye, up, heading, pitch } = window.end, t = ${t};
                const high = Math.exp(Math.log(${FARTHEST}) * (1 - t) + Math.log(0.5) * t) - 0.5;
                const s = Math.min(1, Math.max(0, (t - 0.12) / 0.6)), ease = s * s * (3 - 2 * s);
                const tilt = (-Math.PI / 2 + 0.01) * (1 - ease) + pitch * ease;
                const at = eye.map((v, k) => v + up[k] * high);
                mote.camera.look(at, at.map((v, k) => v + 100 * (Math.cos(tilt) * heading[k] + Math.sin(tilt) * up[k])));
                const from = performance.now(), wait = (ms) => new Promise((done) => setTimeout(done, ms));
                await wait(450);
                while (performance.now() - from < 4000 && mote.renderer.drawn.late > mote.renderer.drawn.pages * 0.002) await wait(50);
            })()`);
            await page.screenshot(`${folder}/${String(i).padStart(3, '0')}.png`);
        }
        for (const text of page.trouble) console.log(`the browser said: ${text}`);
    } finally {
        await page.close();
    }
} finally {
    await server.close();
}
process.exit(0);
