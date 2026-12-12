"""Generate a deterministic external PNG fixture (requires numpy and matplotlib)."""
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np

root = Path(__file__).resolve().parent
rng = np.random.default_rng(42)
t = np.linspace(0, 2, 60)
y = 0.9 * np.sin(2 * np.pi * t) + 0.15 * np.cos(2 * np.pi * t) + rng.normal(0, 0.20, t.size)
design = np.column_stack([np.sin(2 * np.pi * t), np.cos(2 * np.pi * t), np.ones(t.size)])
coefficients = np.linalg.lstsq(design, y, rcond=None)[0]
smooth = np.linspace(0, 2, 500)
fitted = np.column_stack([np.sin(2 * np.pi * smooth), np.cos(2 * np.pi * smooth), np.ones(smooth.size)]) @ coefficients

plt.rcParams.update({"font.family": "DejaVu Sans", "font.size": 12, "axes.labelcolor": "#24384b", "text.color": "#24384b"})
fig, ax = plt.subplots(figsize=(9.2, 4.5), layout="constrained")
ax.set_facecolor("#f5f8fb")
ax.scatter(t, y, s=30, color="#287ab8", alpha=0.92, edgecolors="white", linewidths=0.5,
           label="Noisy observations", zorder=3)
ax.plot(smooth, fitted, color="#df7a21", linewidth=2.6, label="Least-squares sine model", zorder=2)
ax.set(xlabel="Time (s)", ylabel="Amplitude (a.u.)", xlim=(-0.04, 2.04), ylim=(-1.4, 1.4))
ax.set_xticks(np.arange(0, 2.01, 0.25))
ax.grid(color="#dce4ea", linewidth=0.8)
ax.spines[["top", "right"]].set_visible(False)
ax.spines[["bottom", "left"]].set_color("#bbc9d4")
ax.legend(loc="upper right", framealpha=0.98, fontsize=10, facecolor="white", edgecolor="#dce4ea")
(root / "images").mkdir(exist_ok=True)
fig.savefig(root / "images" / "measurement.png", dpi=220, facecolor="white", metadata={"Software": "LaTeX Review sample"})
plt.close(fig)
