// Runs the per-frame drawing only while this window is on screen.
// WebView2 keeps drawing a page after its window is hidden to the tray or minimized, so without
// this the lyrics, seek bar and background kept the graphics card busy with nothing showing.
import { listen } from "@tauri-apps/api/event";
import { getCurrentWindow } from "@tauri-apps/api/window";

let shown = true;
let draw: (() => void) | null = null;
let pending = 0;

function tick() {
  pending = 0;
  if (!running()) return;
  draw?.();
  pending = requestAnimationFrame(tick);
}

const running = () => shown && !document.hidden;

function update() {
  document.documentElement.classList.toggle("paused", !running());   // stops CSS animations too
  if (running() && !pending) pending = requestAnimationFrame(tick);
  if (!running() && pending) { cancelAnimationFrame(pending); pending = 0; }
}

/** Calls `frame` once per screen refresh while the window is visible, and not at all otherwise. */
export async function everyFrame(frame: () => void) {
  draw = frame;
  const win = getCurrentWindow();
  shown = (await win.isVisible()) && !(await win.isMinimized());
  document.addEventListener("visibilitychange", update);
  await listen<{ label: string; visible: boolean }>("window-visible", (e) => {
    if (e.payload.label !== win.label) return;
    shown = e.payload.visible;
    update();
  });
  update();
}
