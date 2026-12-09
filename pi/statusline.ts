/**
 * Claude-Code-style statusline extension (multi-line footer dashboard).
 *
 * Replaces pi's built-in footer via ctx.ui.setFooter() with up to 4 lines:
 *   1. 🦊 {model} :{thinking} │ 🍱 {dir} │ ⛩️ {host} │ 👨🏻‍💻 {user} │ 🌿 {branch} +N ~M
 *   2. 🗻 Context {bar} {pct}% {tokensK}k / {windowK}k tokens  (window is live from the server's /models when reachable)
 *   3. 🍵 Xm Ys │ ↑{inK} ↓{outK} │ 📏 maxOut {outK} │ ♻️ {pct}% cache │ 🚀 N t/s
 *   4. 🔥 GPU {bar} {pct}% │ 🍙 CPU {pct}% │ 🧠 RAM {pct}% │ 🎮 VRAM {pct}% {used}/{total}G │ ⚡ {w}W
 *
 * The 🎮 VRAM segment only appears on hosts with a dedicated GPU (see DISCRETE_GPU_HOSTS,
 * e.g. ftc-1 with an RTX 5070 Ti); on unified-memory hosts RAM alone is shown.
 *
 * Missing data is omitted gracefully. Git/GPU info is fetched asynchronously
 * with throttling and cached; refreshes never block rendering. Toggle with
 * /statusline-toggle (disabled restores the built-in footer).
 */
import type { AssistantMessage } from "@earendil-works/pi-ai";
import type { ExtensionAPI, ExtensionContext, Theme } from "@earendil-works/pi-coding-agent";
import { truncateToWidth, type TUI } from "@earendil-works/pi-tui";
import { execFile } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { hostname } from "node:os";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);
const GIT_TTL_MS = 5000;
const MODEL_LIMITS_TTL_MS = 300000; // re-query the server's /models every ~5 minutes
const MODEL_LIMITS_FAIL_TTL_MS = 60000; // back off retries after a failed fetch
const RATE_TTL_MS = 120000; // show tok/s for ~2 minutes after last response
const RATE_MIN_ELAPSED_MS = 500; // ignore sub-500ms "responses" (noisy rates)
const CTX_BAR_SLOTS = 24;
const GPU_BAR_SLOTS = 10;
// Hosts with a dedicated GPU (own VRAM, separate from system RAM): show a VRAM segment.
// Unified-memory hosts (DGX/Jetson etc.) share RAM with the GPU, so VRAM is omitted there.
const DISCRETE_GPU_HOSTS = new Set(["ftc-1"]); // ftc-1: x86 over Tailscale, RTX 5070 Ti 16G

let enabled = true;
let sessionStart = 0;
let epoch = 0; // incremented on shutdown so stale async work can't repaint

// Git state
let gitCache: { branch?: string; staged: number; modified: number } | undefined;
let lastGitFetch = 0;
let inflight: Promise<void> | undefined;

// Token / cache / tok/s state
let inputCache = 0;
let outputCache = 0;
let cacheReadCache = 0;
let cacheWriteCache = 0;
let cachePct: number | undefined;
let msgStart = 0;
let lastRate: number | undefined;
let lastRateAt = 0;

// GPU state
let gpuCache: { pct: number; watts?: number; vramUsedMiB?: number; vramTotalMiB?: number; at: number } | undefined;
let gpuUnavailable = false; // no nvidia-smi on this host: stop retrying
let gpuInflight: Promise<void> | undefined;
let smiPathPromise: Promise<string> | undefined; // resolves once per session to a working nvidia-smi

// Model limits state (dynamic, from the provider's OpenAI-compatible /models endpoint;
// falls back to the static models.json contextWindow when unavailable)
let modelLimitsCache: { contextWindow?: number; maxOutput?: number } | undefined;
let lastModelLimitsFetch = 0;
let lastModelLimitsFailure = 0; // stamped on failed attempts; backs off retries
let limitsInflight: Promise<void> | undefined;

// System stats state (CPU from /proc/stat deltas, RAM from /proc/meminfo)
let sysStats: { cpuPct?: number; ramPct?: number } | undefined;
let prevCpuSample: { busy: number; total: number } | undefined;
let sysUnavailable = false; // /proc read failed: stop retrying for this session

// Footer / timer state
let tickTimer: ReturnType<typeof setInterval> | undefined;
let slowTimer: ReturnType<typeof setInterval> | undefined;
let footerTuiRef: TUI | undefined; // set in the setFooter factory, cleared in dispose()
let factoryActive = false; // guards against duplicate footer registration

export default function (pi: ExtensionAPI) {
	// --- helpers (need pi/ctx, defined per registration) ---

	function basename(path: string): string {
		const parts = path.split("/").filter(Boolean);
		return parts.length > 0 ? parts[parts.length - 1] : path;
	}

	function formatDuration(ms: number): string {
		const totalSeconds = Math.floor(ms / 1000);
		const minutes = Math.floor(totalSeconds / 60);
		const seconds = totalSeconds % 60;
		return `${minutes}m ${seconds}s`;
	}

	function fmtK(n: number): string {
		if (n <= 0) return "";
		if (n < 1000) return String(Math.round(n));
		return (n / 1000).toFixed(1) + "k";
	}

	function updateCost(ctx: ExtensionContext): void {
		let input = 0;
		let output = 0;
		let cacheRead = 0;
		let cacheWrite = 0;
		for (const e of ctx.sessionManager.getBranch()) {
			if (e.type === "message" && e.message.role === "assistant") {
				const m = e.message as AssistantMessage;
				input += m.usage.input;
				output += m.usage.output;
				cacheRead += m.usage.cacheRead;
				cacheWrite += m.usage.cacheWrite;
			}
		}
		inputCache = input;
		outputCache = output;
		cacheReadCache = cacheRead;
		cacheWriteCache = cacheWrite;
		const denom = input + cacheRead + cacheWrite;
		cachePct = denom > 0 ? Math.round((cacheRead / denom) * 100) : undefined;
	}

	function requestRender(): void {
		footerTuiRef?.requestRender();
	}

	// --- git ---

	async function doRefreshGit(ctx: ExtensionContext, epochAtStart: number): Promise<void> {
		try {
			const { stdout } = await execFileAsync("git", ["-C", ctx.cwd, "status", "--porcelain=v1", "-b"], {
				timeout: 2000,
			});
			let branch: string | undefined;
			let staged = 0;
			let modified = 0;
			for (const line of stdout.split("\n")) {
				if (line.startsWith("## ")) {
					let head = line.slice(3);
					const idx = head.indexOf("...");
					if (idx !== -1) head = head.slice(0, idx);
					// Fresh repo: "## No commits yet on <branch>"
					if (head.startsWith("No commits yet on ")) head = head.slice("No commits yet on ".length);
					// Detached HEAD: "## HEAD (no branch)" or bare "## HEAD"
					if (head === "HEAD" || head.startsWith("HEAD (")) head = "HEAD";
					branch = head || undefined;
				} else if (line.length >= 2) {
					const x = line[0];
					const y = line[1];
					if (x !== " " && x !== "?") staged++;
					if (y !== " " && y !== "?") modified++;
					if (x === "?" && y === "?") modified++;
				}
			}
			if (epochAtStart !== epoch) return; // session shut down mid-flight; discard
			gitCache = { branch, staged, modified };
		} catch {
			// Keep old cache on error.
		} finally {
			if (epochAtStart === epoch) lastGitFetch = Date.now();
		}
	}

	function refreshGit(ctx: ExtensionContext): void {
		if (Date.now() - lastGitFetch < GIT_TTL_MS) return;
		if (inflight) return;
		const epochAtStart = epoch;
		inflight = doRefreshGit(ctx, epochAtStart)
			.then(() => {
				if (epochAtStart !== epoch) return; // don't repaint a dead session
				requestRender();
			})
			.catch(() => {})
			.finally(() => {
				inflight = undefined;
			});
	}

	// --- GPU ---

	// Resolve a working nvidia-smi once per session, probing candidates in order:
	// 1. WSL2: /usr/lib/wsl/lib/nvidia-smi — that dir is added to PATH only by login
	//    shells (/etc/profile.d/wsl-gpu.sh), so non-login processes (like pi) can't
	//    resolve the bare name; the absolute path always works when the file exists.
	// 2. Native Linux / WSL login shells: bare "nvidia-smi" from PATH.
	// Throws (cached) if neither works, so hosts without an NVIDIA GPU stop retrying.
	async function resolveNvidiaSmi(): Promise<string> {
		if (!smiPathPromise) {
			smiPathPromise = (async () => {
				const candidates: string[] = [];
				if (existsSync("/usr/lib/wsl/lib/nvidia-smi")) candidates.push("/usr/lib/wsl/lib/nvidia-smi");
				candidates.push("nvidia-smi");
				for (const candidate of candidates) {
					try {
						await execFileAsync(candidate, ["--query-gpu=utilization.gpu", "--format=csv,noheader,nounits"], { timeout: 2000 });
						return candidate;
					} catch {
						// ENOENT or non-zero exit: try the next candidate
					}
				}
				throw new Error("nvidia-smi not found");
			})();
		}
		return smiPathPromise;
	}

	async function doRefreshGpu(epochAtStart: number): Promise<void> {
		try {
			const discreteVram = DISCRETE_GPU_HOSTS.has(hostname());
			const query = discreteVram
				? "--query-gpu=utilization.gpu,power.draw,memory.used,memory.total"
				: "--query-gpu=utilization.gpu,power.draw";
			const smiPath = await resolveNvidiaSmi();
			const { stdout } = await execFileAsync(smiPath, [query, "--format=csv,noheader,nounits"], { timeout: 2000 });
			const firstLine = stdout.split("\n").map((l) => l.trim()).find((l) => l.length > 0);
			const fields = firstLine ? firstLine.split(",") : [];
			const first = Number(fields[0]?.trim());
			if (epochAtStart !== epoch) return;
			if (Number.isFinite(first) && first >= 0 && first <= 100) {
				const watts = Number(fields[1]?.trim());
				const vramUsedMiB = Number(fields[2]?.trim());
				const vramTotalMiB = Number(fields[3]?.trim());
				gpuCache = {
					pct: first,
					watts: Number.isFinite(watts) && watts >= 0 ? watts : undefined,
					vramUsedMiB: Number.isFinite(vramUsedMiB) && vramUsedMiB >= 0 ? vramUsedMiB : undefined,
					vramTotalMiB: Number.isFinite(vramTotalMiB) && vramTotalMiB > 0 ? vramTotalMiB : undefined,
					at: Date.now(),
				};
				gpuUnavailable = false;
			} else {
				gpuUnavailable = true;
				gpuCache = undefined;
			}
		} catch {
			// No nvidia-smi (or it failed): stop retrying for the rest of the session.
			// Epoch-guarded so a stale failure can't disable the GPU row after shutdown.
			if (epochAtStart !== epoch) return;
			gpuUnavailable = true;
			gpuCache = undefined;
		}
	}

	function refreshGpu(): void {
		if (gpuUnavailable || gpuInflight) return;
		const epochAtStart = epoch;
		gpuInflight = doRefreshGpu(epochAtStart)
			.then(() => {
				if (epochAtStart !== epoch) return;
				requestRender();
			})
			.catch(() => {})
			.finally(() => {
				gpuInflight = undefined;
			});
	}

	// --- model limits (dynamic context window / max output from the provider) ---

	async function doRefreshModelLimits(ctx: ExtensionContext, epochAtStart: number): Promise<void> {
		const model = ctx.model;
		if (!model?.baseUrl) return;
		const modelId = model.id; // capture so a model switch mid-flight can't commit stale limits
		try {
			// Let pi resolve provider auth (including "!cmd" apiKey values); never read key files here.
			const auth = await ctx.modelRegistry.getApiKeyAndHeaders(model);
			if (epochAtStart !== epoch) return; // session shut down mid-flight; discard
			const apiKey = auth.ok ? auth.apiKey : undefined;
			const base = model.baseUrl.replace(/\/+$/, "");
			const res = await fetch(`${base}/models`, {
				headers: apiKey ? { Authorization: `Bearer ${apiKey}` } : undefined,
				signal: AbortSignal.timeout(5000),
			});
			if (!res.ok) {
				lastModelLimitsFailure = Date.now();
				return;
			}
			const body = (await res.json()) as {
				data?: Array<{ id?: string; max_input_tokens?: number; max_output_tokens?: number }>;
			};
			const entry = body.data?.find((m) => m.id === modelId);
			if (!entry) {
				lastModelLimitsFailure = Date.now(); // model not listed: keep last good values, back off retries
				return;
			}
			const contextWindow = Number(entry.max_input_tokens);
			const maxOutput = Number(entry.max_output_tokens);
			const nextWindow = Number.isFinite(contextWindow) && contextWindow > 0 ? contextWindow : undefined;
			const nextMax = Number.isFinite(maxOutput) && maxOutput > 0 ? maxOutput : undefined;
			if (epochAtStart !== epoch) return;
			if (nextWindow == null && nextMax == null) {
				lastModelLimitsFailure = Date.now(); // no usable limits: keep last good values, back off retries
				return;
			}
			if (ctx.model?.id !== modelId) return; // model switched mid-flight; discard stale limits
			modelLimitsCache = { contextWindow: nextWindow, maxOutput: nextMax };
			lastModelLimitsFetch = Date.now();
			lastModelLimitsFailure = 0; // success: clear failure backoff
		} catch {
			// Server unreachable or bad payload: keep the last good values (or stay unknown).
			lastModelLimitsFailure = Date.now();
		}
	}

	function refreshModelLimits(ctx: ExtensionContext): void {
		if (!ctx.model?.baseUrl) return;
		if (Date.now() - lastModelLimitsFetch < MODEL_LIMITS_TTL_MS) return;
		if (Date.now() - lastModelLimitsFailure < MODEL_LIMITS_FAIL_TTL_MS) return; // failed recently: back off
		if (limitsInflight) return;
		const epochAtStart = epoch;
		limitsInflight = doRefreshModelLimits(ctx, epochAtStart)
			.then(() => {
				if (epochAtStart !== epoch) return; // don't repaint a dead session
				requestRender();
			})
			.catch(() => {})
			.finally(() => {
				limitsInflight = undefined;
			});
	}

	// --- system stats (CPU + RAM from /proc, synchronous) ---

	function refreshSys(): void {
		if (sysUnavailable) return;
		try {
			// CPU: first "cpu ..." line of /proc/stat; busy = total - idle - iowait
			const statLine = readFileSync("/proc/stat", "utf8").split("\n", 1)[0];
			const nums = statLine.split(/\s+/).slice(1).map(Number);
			let total = 0;
			let idleAll = 0;
			for (let i = 0; i < nums.length; i++) {
				const v = Number.isFinite(nums[i]) ? nums[i] : 0;
				total += v;
				if (i === 3 || i === 4) idleAll += v; // idle, iowait
			}
			const busy = total - idleAll;
			let cpuPct: number | undefined;
			if (prevCpuSample) {
				const dTotal = total - prevCpuSample.total;
				const dBusy = busy - prevCpuSample.busy;
				if (dTotal > 0) cpuPct = Math.max(0, Math.min(100, Math.round((dBusy / dTotal) * 100)));
			}
			prevCpuSample = { busy, total };

			// RAM: MemTotal / MemAvailable (kB) from /proc/meminfo
			const meminfo = readFileSync("/proc/meminfo", "utf8");
			const memTotal = Number(meminfo.match(/^MemTotal:\s+(\d+)/m)?.[1]);
			const memAvail = Number(meminfo.match(/^MemAvailable:\s+(\d+)/m)?.[1]);
			let ramPct: number | undefined;
			if (Number.isFinite(memTotal) && memTotal > 0 && Number.isFinite(memAvail)) {
				ramPct = Math.max(0, Math.min(100, Math.round(((memTotal - memAvail) / memTotal) * 100)));
			}

			sysStats = { cpuPct, ramPct };
		} catch {
			// /proc unreadable: stop retrying for the rest of the session.
			sysUnavailable = true;
			sysStats = undefined;
			prevCpuSample = undefined;
		}
		requestRender();
	}

	// --- footer factory (single code path) ---

	function makeFooterFactory(ctx: ExtensionContext): NonNullable<Parameters<ExtensionContext["ui"]["setFooter"]>[0]> {
		return (tui, theme, footerData) => {
			const unsub = footerData.onBranchChange(() => tui.requestRender());
			footerTuiRef = tui;
			return {
				dispose() {
					unsub();
					if (footerTuiRef === tui) footerTuiRef = undefined;
					factoryActive = false;
				},
				invalidate() {},
				render(width: number): string[] {
					const lines: string[] = [];

					// Line 1: model / thinking │ dir │ host │ user │ [git]
					const modelName = ctx.model?.name ?? ctx.model?.id ?? "?";
					const seg1: string[] = [];
					let modelSeg = `${theme.fg("accent", "🦊")} ${modelName}`;
					const level = ctx.thinkingLevel;
					if (level && level !== "off") modelSeg += ` :${level}`;
					seg1.push(modelSeg);
					seg1.push(`🍱 ${basename(ctx.cwd)}`);
					seg1.push(`⛩️ ${hostname()}`);
					seg1.push(`👨🏻‍💻 ${process.env.USER ?? process.env.LOGNAME ?? "??"}`);
					if (gitCache?.branch) {
						let gitSeg = `🌿 ${gitCache.branch}`;
						if (gitCache.staged > 0) gitSeg += theme.fg("success", ` +${gitCache.staged}`);
						if (gitCache.modified > 0) gitSeg += theme.fg("warning", ` ~${gitCache.modified}`);
						seg1.push(gitSeg);
					}
					lines.push(seg1.join(theme.fg("dim", " │ ")));

					// Line 2: context usage bar (dynamic server limits win over the static catalog entry)
					const u = ctx.getContextUsage();
					if (u) {
						const contextWindow = modelLimitsCache?.contextWindow ?? u.contextWindow;
						const pct = u.tokens != null && contextWindow > 0 ? (u.tokens / contextWindow) * 100 : (u.percent ?? null);
						if (pct != null) {
							const clamped = Math.max(0, Math.min(100, pct));
							const filled = Math.round((clamped / 100) * CTX_BAR_SLOTS);
							const bar =
								"▓".repeat(filled) + "░".repeat(CTX_BAR_SLOTS - filled);
							const color = clamped > 95 ? "error" : clamped >= 80 ? "warning" : "success";
							let l2 = `🗻 Context ${theme.fg(color, bar)} ${Math.round(clamped)}%`;
							if (u.tokens != null) {
								l2 += ` ${Math.round(u.tokens / 1000)}k / ${Math.round(contextWindow / 1000)}k tokens`;
							}
							lines.push(l2);
						} else if (u.tokens != null) {
							lines.push(`🗻 Context ${Math.round(u.tokens / 1000)}k tokens`);
						}
					}

					// Line 3: duration │ tokens │ cache-hit │ tok/s
					const seg3: string[] = [];
					if (sessionStart > 0) seg3.push(`🍵 ${formatDuration(Date.now() - sessionStart)}`);
					if (inputCache > 0) seg3.push(`↑${fmtK(inputCache)}`);
					if (outputCache > 0) seg3.push(`↓${fmtK(outputCache)}`);
					if (modelLimitsCache?.maxOutput != null) seg3.push(`📏 maxOut ${fmtK(modelLimitsCache.maxOutput)}`);
					if (cachePct != null) seg3.push(`♻️ ${cachePct}% cache`);
					if (lastRate != null && Date.now() - lastRateAt < RATE_TTL_MS) {
						seg3.push(`🚀 ${Math.round(lastRate)} t/s`);
					}
					if (seg3.length > 0) lines.push(seg3.join(theme.fg("dim", " │ ")));

					// Line 4: GPU │ CPU │ RAM │ power (omit missing parts; omit line if all missing)
					const seg4: string[] = [];
					if (gpuCache) {
						const gFilled = Math.round((Math.max(0, Math.min(100, gpuCache.pct)) / 100) * GPU_BAR_SLOTS);
						const gBar = "▓".repeat(gFilled) + "░".repeat(GPU_BAR_SLOTS - gFilled);
						seg4.push(`🔥 GPU ${theme.fg("dim", gBar)} ${Math.round(gpuCache.pct)}%`);
					}
					if (sysStats?.cpuPct != null) seg4.push(`🍙 CPU ${sysStats.cpuPct}%`);
					if (sysStats?.ramPct != null) seg4.push(`🧠 RAM ${sysStats.ramPct}%`);
					if (gpuCache?.vramUsedMiB != null && gpuCache?.vramTotalMiB != null) {
						const vramPct = Math.max(0, Math.min(100, Math.round((gpuCache.vramUsedMiB / gpuCache.vramTotalMiB) * 100)));
						const fmtG = (mib: number) => (mib / 1024).toFixed(1);
						seg4.push(`🎮 VRAM ${vramPct}% ${fmtG(gpuCache.vramUsedMiB)}/${fmtG(gpuCache.vramTotalMiB)}G`);
					}
					if (gpuCache?.watts != null) seg4.push(`⚡ ${Math.round(gpuCache.watts)}W`);
					if (seg4.length > 0) lines.push(seg4.join(theme.fg("dim", " │ ")));

					return lines.map((line) => truncateToWidth(line, width));
				},
			};
		};
	}

	// --- timers (created only from session_start / toggle-on; cleared idempotently) ---

	function startTimers(ctx: ExtensionContext): void {
		if (!tickTimer) {
			tickTimer = setInterval(() => requestRender(), 1000); // drives 🍵 and 🚀 expiry
		}
		if (!slowTimer) {
			slowTimer = setInterval(() => {
				refreshGit(ctx);
				refreshGpu();
				refreshModelLimits(ctx);
				refreshSys();
			}, 10000);
		}
	}

	function stopTimers(): void {
		if (tickTimer) {
			clearInterval(tickTimer);
			tickTimer = undefined;
		}
		if (slowTimer) {
			clearInterval(slowTimer);
			slowTimer = undefined;
		}
	}

	function ensureFooter(ctx: ExtensionContext): void {
		if (!enabled || factoryActive) return; // no duplicate registration
		factoryActive = true;
		ctx.ui.setFooter(makeFooterFactory(ctx));
	}

	// --- events ---

	pi.on("session_start", (_event, ctx) => {
		sessionStart = Date.now();
		updateCost(ctx);
		ensureFooter(ctx);
		if (!enabled) return; // don't spawn background polls for a disabled statusline
		refreshGit(ctx);
		refreshGpu();
		refreshModelLimits(ctx);
		refreshSys();
		startTimers(ctx);
	});

	pi.on("model_select", (_event, ctx) => {
		lastModelLimitsFetch = 0; // different model: re-query its limits
		lastModelLimitsFailure = 0; // clear any failure backoff from the previous model
		refreshModelLimits(ctx);
		requestRender();
	});

	pi.on("thinking_level_select", () => {
		requestRender();
	});

	pi.on("turn_end", (_event, ctx) => {
		updateCost(ctx);
		requestRender();
		refreshGit(ctx);
	});

	pi.on("agent_settled", (_event, ctx) => {
		updateCost(ctx);
		requestRender();
		refreshGit(ctx);
	});

	pi.on("message_start", () => {
		msgStart = Date.now();
	});

	pi.on("message_end", (event) => {
		const msg = event.message;
		if (msg.role !== "assistant") return;
		const usage = (msg as AssistantMessage).usage;
		if (!usage || usage.output <= 0) return;
		const elapsed = Date.now() - msgStart;
		if (elapsed > RATE_MIN_ELAPSED_MS) {
			lastRate = usage.output / (elapsed / 1000);
			lastRateAt = Date.now();
		}
	});

	pi.on("session_shutdown", (_event, ctx) => {
		epoch++; // invalidate any in-flight git/GPU fetches
		stopTimers();
		if (ctx.hasUI) ctx.ui.setFooter(undefined); // restore built-in footer
		factoryActive = false;
		footerTuiRef = undefined;
		sessionStart = 0;
		gitCache = undefined;
		lastGitFetch = 0;
		inflight = undefined;
		inputCache = 0;
		outputCache = 0;
		cacheReadCache = 0;
		cacheWriteCache = 0;
		cachePct = undefined;
		msgStart = 0;
		lastRate = undefined;
		lastRateAt = 0;
		gpuCache = undefined;
		gpuUnavailable = false;
		gpuInflight = undefined;
		modelLimitsCache = undefined;
		lastModelLimitsFetch = 0;
		lastModelLimitsFailure = 0;
		limitsInflight = undefined;
		sysStats = undefined;
		prevCpuSample = undefined;
		sysUnavailable = false;
	});

	pi.registerCommand("statusline-toggle", {
		description: "Toggle Claude-style statusline footer",
		handler: async (_args, ctx) => {
			enabled = !enabled;
			if (enabled) {
				if (!sessionStart) sessionStart = Date.now();
				updateCost(ctx);
				refreshGit(ctx);
				refreshGpu();
				refreshModelLimits(ctx);
				refreshSys();
				startTimers(ctx);
				ensureFooter(ctx);
			} else {
				stopTimers();
				prevCpuSample = undefined; // avoid a delta across the disabled interval
				if (ctx.hasUI) ctx.ui.setFooter(undefined);
				factoryActive = false;
				footerTuiRef = undefined;
			}
			if (ctx.hasUI)
				ctx.ui.notify(enabled ? "Statusline enabled" : "Statusline disabled (built-in footer restored)", "info");
		},
	});
}