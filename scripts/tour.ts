/**
 * WHY: pictures of many places from one start of the page, which is quicker than a start for each. Usage:
 *   node scripts/tour.ts scratch/a home orbit 1 2 dusk "name=script"
 */
import { openPage, ready } from './chrome.ts';
import { serve } from './serve.ts';

const [out = 'scratch/tour', ...views] = process.argv.slice(2);
const press = (key: string): string => `dispatchEvent(new KeyboardEvent('keydown', { code: '${/\d/.test(key) ? 'Digit' : 'Key'}${key}', key: '${key.toLowerCase()}' }));`;
const DUSK = `mote.time(17.93); const c = mote.camera, s = mote.sun(), u = c.up, d = s.reduce((t, v, k) => t + v * u[k], 0);
    const h = s.map((v, k) => v - d * u[k]), l = Math.hypot(...h); c.heading = h.map((v) => v / l); c.pitch = 0.08;`;
const SCRIPTS: Record<string, string> = { home: '', orbit: press('O'), dusk: DUSK };
const server = await serve();
try {
    const page = await openPage(server.url, { width: 1920, height: 1080 });
    try {
        await ready(page);
        await page.evaluate(`document.getElementById('toggle').click()`);
        for (const view of views) {
            const cut = view.indexOf('=');
            const name = cut > 0 ? view.slice(0, cut) : view;
            const script = cut > 0 ? view.slice(cut + 1) : SCRIPTS[view] ?? press(view);
            await page.evaluate(`(async () => { const mote = window.mote; ${script} })()`);
            // Until nothing on the screen is late any more, or for eight seconds.
            const took = await page.evaluate<string>(`(async () => {
                const t = performance.now(), wait = (ms) => new Promise((done) => setTimeout(done, ms));
                await wait(1500);
                while (performance.now() - t < 8000 && mote.renderer.drawn.late > mote.renderer.drawn.pages * 0.002) await wait(200);
                await wait(700);
                const { pages, late, splats } = mote.renderer.drawn;
                return ((performance.now() - t) / 1000).toFixed(1) + ' s, ' + pages + ' bricks, ' + late + ' late, ' + (splats / 1e6).toFixed(1) + ' M splats, ' + document.getElementById('rate').textContent;
            })()`);
            await page.screenshot(`${out}-${name}.png`);
            console.log(`${name}: ${took}`);
        }
        for (const text of page.trouble) console.log(`the browser said: ${text}`);
    } finally {
        await page.close();
    }
} finally {
    await server.close();
}
process.exit(0);
